defmodule NativeElixirPdfUtilities.HtmlToPdf.GaugeDirectionBrowserParityTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare}

  @moduletag :browser_parity

  # CSS Writing Modes 3 (10 December 2019), §2.1 defines inline direction.
  # Chromium supplies the native colors and horizontal control geometry.
  test "inherited RTL and explicit overrides place gauge fills, thumbs and ticks on the expected side" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/html_gauge_direction.html"),
        render_opts: [forms: :static],
        dpi: 96,
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1
    track = <<239, 239, 239>>
    blue = <<0, 117, 255>>

    for source <- ["native", "chromium"] do
      page = PdfVisualCompare.read_ppm!(Path.join(stats.artifact_dir, "#{source}-1.ppm"))
      pixel = fn x, y -> binary_part(page.pixels, (y * page.width + x) * 3, 3) end

      # Sample the center of each quarter of the 200px track.
      for {y, color} <- [{32, <<16, 124, 16>>}, {64, blue}, {96, blue}] do
        samples = fn row -> Enum.map([45, 95, 145, 195], &pixel.(&1, row)) end
        assert samples.(y) == [track, track, track, track]
        assert samples.(y + 96) == [track, track, track, color]
        assert samples.(y + 192) == [track, track, color, color]
        assert samples.(y + 288) == [color, color, color, color]
        assert samples.(y + 384) == [color, track, track, track]
      end

      # Above the track only the thumb paints. The final step tie resolves to 60.
      for {x, y} <- [{212, 96}, {166, 192}, {120, 288}, {28, 384}, {74, 480}, {102, 512}] do
        assert pixel.(x, y - 6) == blue
      end

      assert pixel.(174, 201) == <<136, 68, 34>>
      assert pixel.(64, 489) == <<136, 68, 34>>
    end
  end
end
