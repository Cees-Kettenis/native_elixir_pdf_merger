alias NativeElixirPdfUtilities.TestSupport.Paths

defmodule NativeElixirPdfUtilities.HtmlToPdf.ControlSemanticsBrowserParityTest do
  use ExUnit.Case, async: true
  alias NativeElixirPdfUtilities.TestSupport.PdfVisualCompare
  @moduletag :browser_parity

  # HTML Living Standard §4.16 and directionality, checked 2026-12-30.
  # Compare the labels independently of platform-specific widget artwork.
  test "initial control states select the same printed labels as Chromium" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/html_initial_selector_labels.html"),
        artifact_dir: "tmp/browser_parity/html_initial_selector_labels",
        render_opts: [forms: :static, system_font_discovery: false],
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1

    for name <- ["native.pdf", "chromium.pdf"] do
      pdf = File.read!(Path.join(stats.artifact_dir, name))
      assert {:ok, text} = NativeElixirPdfUtilities.Text.extract(pdf)

      assert String.replace(text, ~r/\s/u, "") ==
               "LockedLowLockedExactLockedDateSliderDisabledListExactInsideLowOutsideLateOutside" <>
                 "ExemptRequiredInvalidTextHintNumberHintAreaHintBoxRadioWordRTLNoteRTLExplicitRTL"
    end
  end

  test "display: contents suppresses replaced controls and keeps ordinary container text" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/html_display_contents_controls.html"),
        artifact_dir: "tmp/browser_parity/html_display_contents_controls",
        render_opts: [forms: :static],
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1
  end

  test "visible datalist fallback and closed initial suggestions match untouched Chromium" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/html_datalist_visible_closed.html"),
        artifact_dir: "tmp/browser_parity/html_datalist_visible_closed",
        render_opts: [forms: :static],
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.scripting == :disabled and stats.page_count == 1
  end
end
