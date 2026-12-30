defmodule NativeElixirPdfUtilities.HtmlToPdf.ListMarkerPlacementBrowserParityTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare}
  alias NativeElixirPdfUtilities.Text

  @moduletag :browser_parity

  # CSS Lists Level 3, 9 July 2020 WD, sections 3 and 3.5. Chromium
  # preserves forced lines in generated markers and aligns them at start.
  test "outside markers follow the list direction and preserve generated lines" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/list_marker_placement.html"),
        regions: [
          ltr: {12, 0, 18, 18},
          rtl: {210, 18, 26, 18},
          nested: {180, 36, 20, 18},
          escaped_break: {12, 126, 18, 36},
          attribute_break: {18, 162, 12, 36}
        ]
      )

    assert stats.page_count == 1 and stats.scripting == :disabled

    for engine <- ["native", "chromium"] do
      path = Path.join(stats.artifact_dir, engine <> ".pdf")
      assert {:ok, %{pages: [%{spans: spans}]}} = Text.extract_file_spans(path)
      by_text = Map.new(spans, &{&1.text, &1})
      assert_in_delta by_text["Alpha"].x, 30, 0.01
      assert_in_delta by_text["12"].x, 217.63, 0.01
      assert_in_delta by_text["Beta"].end_x, 210, 0.01
      assert_in_delta by_text["Gamma"].end_x, 180, 0.01
      assert_in_delta by_text["Delta"].end_x, 210, 0.01
      assert_in_delta by_text["Echo"].end_x, 210, 0.01

      for {first, last} <- [{"A", "BB"}, {"C", "D"}] do
        assert_in_delta by_text[first].x, by_text[last].x, 0.01
        assert_in_delta by_text[last].end_x, 30, 0.01
        assert_in_delta by_text[last].y - by_text[first].y, 18, 0.01
      end
    end
  end
end
