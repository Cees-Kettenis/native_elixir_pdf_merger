defmodule NativeElixirPdfUtilities.HtmlToPdf.SvgImageUrlQueryBrowserParityTest do
  use ExUnit.Case, async: true
  @moduletag :browser_parity

  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare}

  # RFC 3986 (January 2005), sections 3.3 and 3.4 separate path and query.
  test "versioned local SVG images and CSS backgrounds match Chromium" do
    fixture = Paths.fixture("html_to_pdf/browser_parity/svg_image_url_query.html")
    asset = {:file, Paths.fixture("html_to_pdf/browser_parity/assets/embedded-static.svg")}

    assets = %{
      "assets/embedded-static.svg?v=1" => asset,
      "assets/embedded-static.svg?v=2" => asset
    }

    stats =
      PdfVisualCompare.assert_browser_match!(fixture,
        render_opts: [fonts: [], assets: assets],
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1
  end
end
