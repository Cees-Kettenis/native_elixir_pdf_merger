defmodule NativeElixirPdfUtilities.HtmlToPdf.PdfPreviewBrowserParityTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.HtmlToPdf.PngDecoder
  alias NativeElixirPdfUtilities.{HtmlToPdf, Render}
  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare}

  @moduletag :browser_parity
  @moduletag :document_preview

  test "independent preview images and emphasis fonts survive a single HTML render" do
    # Chromium receives the standalone sheet twice. The resolver makes two fresh sheets.
    assert {:ok, pdf} =
             HtmlToPdf.render("<p>HELLO</p>",
               page_size: {120, 64},
               margin: 0,
               system_font_discovery: false
             )

    assert {:ok, sheet} = Render.contact_sheet(pdf, width: 120)
    uri = "data:image/png;base64," <> Base.encode64(sheet)

    # CSS Text Decoration 3 (5 May 2022) §3.1. Only the fallback faces contain W.
    fonts = [
      %{family: "Primary", path: Paths.fixture("fonts/selected-container-sans.ttf")},
      %{family: "Regular", path: Paths.project("priv/fonts/dejavu/DejaVuSans.ttf")},
      %{family: "Heavy", path: Paths.project("priv/fonts/dejavu/DejaVuSans-Bold.ttf")}
    ]

    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/preview_font_isolation.html"),
        render_opts: [
          fonts: fonts,
          system_font_discovery: false,
          asset_resolver: fn _ -> Render.contact_sheet(pdf, width: 120) end
        ],
        chromium_transform: &String.replace(&1, ["first.png", "second.png"], uri),
        regions: [
          first: {0, 0, 120, 64},
          second: {120, 0, 120, 64},
          regular: {0, 72, 120, 72},
          heavy: {120, 72, 120, 72}
        ],
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1
    [first, second, regular, heavy] = hd(stats.pages).regions
    assert first.native_ink_pixels == second.native_ink_pixels
    assert heavy.native_ink_pixels > regular.native_ink_pixels
  end

  test "a PDF preview preserves the page and a crop through the transformed border" do
    # Both source PDFs already have independent Poppler rasters in the shared comparison.
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/flex_column_wrap.html"),
        artifact_dir: Paths.project("tmp/browser_parity/pdf_preview"),
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1

    for engine <- ["native", "chromium"] do
      pdf = File.read!(Path.join(stats.artifact_dir, engine <> ".pdf"))
      reference = PdfVisualCompare.read_ppm!(Path.join(stats.artifact_dir, engine <> "-1.ppm"))
      assert %{width: 300, height: 420} = reference

      assert {:ok, png} = Render.page(pdf, 1, dpi: 72)
      preview = PdfVisualCompare.assert_preview!(png, reference)

      assert {:ok, region} = Render.page(pdf, 1, dpi: 72, region: [16, 296, 128, 350])
      assert {:ok, %{width_px: 112, height_px: 54} = crop} = PngDecoder.decode(region, nil, false)

      for y <- 0..53 do
        assert binary_part(crop.data, y * 112 * 3, 112 * 3) ==
                 binary_part(preview.data, ((296 + y) * 300 + 16) * 3, 112 * 3)
      end

      assert binary_part(crop.data, (51 * 112 + 54) * 3, 3) == <<0, 255, 0>>
    end
  end

  test "the default resolution preserves an invoice's logo and printed total" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/documents/invoice.html"),
        artifact_dir: Paths.project("tmp/browser_parity/pdf_preview_invoice"),
        render_opts: [page_size: :a4],
        chromium_page_size: :a4,
        max_changed_ratio: 0.01,
        max_average_delta: 0.05
      )

    pdf = File.read!(Path.join(stats.artifact_dir, "native.pdf"))

    # The shared browser comparison runs at 72 DPI. Render the same PDF once
    # with Poppler at the preview API's default density to avoid resampling.
    assert [%{width: 1191, height: 1684} = reference] =
             PdfVisualCompare.rasterize_pdf!(pdf,
               artifact_dir: Path.join(stats.artifact_dir, "preview"),
               dpi: 144
             )

    assert {:ok, png} = Render.page(pdf, 1)
    preview = PdfVisualCompare.assert_preview!(png, reference)
    assert binary_part(preview.data, (128 * preview.width_px + 160) * 3, 3) == <<29, 78, 216>>
    assert binary_part(preview.data, (128 * preview.width_px + 268) * 3, 3) == <<250, 204, 21>>

    # Isolate the digits of 1,485.00. Even losing the entire amount would
    # affect less than 1% of this page, so check its dark ink separately.
    ink = fn pixels ->
      for y <- 746..785,
          x <- 950..1110,
          :binary.at(pixels, (y * reference.width + x) * 3) < 125,
          reduce: 0 do
        count -> count + 1
      end
    end

    expected = ink.(reference.pixels)
    assert expected > 1500
    assert_in_delta ink.(preview.data), expected, expected * 0.05
  end

  test "rotated fields preserve their values on both pages without saved appearances" do
    pdf = File.read!(Paths.fixture("pdf_page_content/rotated-form-fields.pdf"))

    references =
      PdfVisualCompare.rasterize_pdf!(pdf,
        artifact_dir: Paths.project("tmp/browser_parity/pdf_preview_fields"),
        dpi: 144
      )

    assert length(references) == 2
    assert {:ok, [_, _] = previews} = Render.pages(pdf)
    Enum.zip_with(previews, references, &PdfVisualCompare.assert_preview!/2)

    # ISO 32000-1 Table 165. The Invisible bit must preserve all four Widget
    # appearances, including generated text on a rotated page.
    assert length(:binary.matches(pdf, "/F 4")) == 4
    flagged = :binary.replace(pdf, "/F 4", "/F 5", [:global])
    assert {:ok, ^previews} = Render.pages(flagged)
  end
end
