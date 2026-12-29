defmodule NativeElixirPdfUtilities.HtmlToPdf.ComparisonBrowserParityTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.{Compare, HtmlToPdf, Stamp}
  alias NativeElixirPdfUtilities.TestSupport.{BrowserFixturePages, Paths, PdfVisualCompare}

  @moduletag :browser_parity

  test "review sheets preserve the source swatches and highlight the changed bottom stripe" do
    fixture = Paths.fixture("html_to_pdf/browser_parity/flex_column_wrap.html")

    reference =
      BrowserFixturePages.reference(
        fixture,
        [],
        &PdfVisualCompare.prepare_fixture_page_references!/4
      ) ||
        PdfVisualCompare.prepare_browser_reference!(fixture)

    [page] = reference.pages
    assert %{width: 300, height: 420} = chromium = PdfVisualCompare.read_ppm!(page)
    assert pixel(chromium, 70, 347) == {0, 255, 0}

    html = File.read!(fixture)
    assert {:ok, original} = HtmlToPdf.render(html)
    assert {:ok, revised} = HtmlToPdf.render(String.replace(html, "lime", "red"))

    for {presentation, width, panels} <- [
          {:side_by_side, 1190, [{28, :original}, {604, :revised}]},
          {:tracked_changes, 842, [{28, :revised}]},
          {:overlay, 595, [{28, :overlay}]}
        ] do
      assert {:ok, review} =
               Compare.visual(original, revised, presentation: presentation, summary: false)

      assert [%{width: ^width, height: 842} = sheet] =
               PdfVisualCompare.rasterize_pdf!(review,
                 artifact_dir: Paths.project("tmp/browser_parity/comparison/#{presentation}")
               )

      for {left, side} <- panels do
        # At 72 dpi the sheet's 738 pt body fits this 300 x 420 pt reference
        # by height, except in the narrower 521 pt tracked-changes panel.
        scale = if presentation == :tracked_changes, do: 521 / 300, else: 738 / 420
        sample = fn x, y -> pixel(sheet, left + floor(x * scale), 64 + floor(y * scale)) end

        for x <- [25, 48, 75, 99, 120], y <- [20, 35, 55, 295, 310] do
          assert sample.(x, y) == pixel(chromium, x, y)
        end

        # The overlay keeps red from the revision and green/blue from the
        # original. A single 14% amber highlight covers each modified stripe.
        for x <- [20, 70, 120] do
          {red, green, blue} = sample.(x, 347)
          {_, source_green, _} = pixel(chromium, x, 347)
          expected_red = if side == :original, do: 0, else: 255
          expected_green = if side == :revised, do: 0, else: source_green
          assert_in_delta red, 0.86 * expected_red + 0.14 * 204, 2
          assert_in_delta green, 0.86 * expected_green + 0.14 * 122, 2
          assert blue == 0
        end
      end
    end

    # Reuse Chromium's lime stripe for two levels of PDF transparency.
    # Each stamp applies its opacity to the whole group (ISO 32000-1 §11.6.6).
    assert {:ok, blank} = HtmlToPdf.render("", page_size: {300, 420}, margin: 0)
    assert {:ok, half} = Stamp.overlay(blank, original, opacity: 0.5)
    assert {:ok, light} = Stamp.overlay(blank, half, opacity: 0.25)
    assert {:ok, dark} = Stamp.overlay(blank, half, opacity: 0.75)
    assert {:ok, review} = Compare.visual(light, dark, pages: :changed, summary: false)

    assert [%{width: 1190} = sheet] =
             PdfVisualCompare.rasterize_pdf!(review,
               artifact_dir: Paths.project("tmp/browser_parity/comparison/transparency")
             )

    {0, green, 0} = pixel(chromium, 70, 347)

    for {left, opacity} <- [{28, 0.25}, {604, 0.75}] do
      {r, g, b} = pixel(sheet, left + floor(70 * 738 / 420), 64 + floor(347 * 738 / 420))
      white = 255 * (1 - 0.5 * opacity)
      assert_in_delta r, 0.86 * white + 0.14 * 204, 2
      assert_in_delta g, 0.86 * green + 0.14 * 122, 2
      assert_in_delta b, 0.86 * white, 2
    end
  end

  defp pixel(page, x, y) do
    <<red, green, blue>> = binary_part(page.pixels, (page.width * y + x) * 3, 3)
    {red, green, blue}
  end
end
