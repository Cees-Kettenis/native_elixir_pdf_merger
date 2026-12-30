defmodule NativeElixirPdfUtilities.HtmlToPdf.FlowLayoutBrowserParityTest do
  use ExUnit.Case, async: true
  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare}
  @moduletag :browser_parity

  # CSS Display 3, 5 June 2026, §2.5 and CSS 2.1 §9.2.1.1.
  # A sheet wrapper would supply the missing containing block under test.
  test "boxless body and heading share root lines around a block" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/html_display_contents_root.html"),
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1
  end

  test "flow algorithms retain color and line geometry" do
    # The existing grid sheet has space, but embedding this source changed a
    # native rule endpoint by one raster pixel (maximum channel delta 7).
    # Keep its original canvas rather than weakening exact sheet equivalence.
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/flow_layout_algorithms.html"),
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1
  end
end
