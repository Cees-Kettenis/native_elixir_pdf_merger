defmodule NativeElixirPdfUtilities.HtmlToPdf.SelectDefaultButtonsBrowserParityTest do
  use ExUnit.Case, async: true
  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare}
  @moduletag :browser_parity

  # HTML Living Standard §4.10.6, §4.10.22.2 and §4.16, checked 2026-12-30.
  # Print only the :default labels to isolate selection from native control artwork.
  test "customizable selects leave the default label on the first submit button per form" do
    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/html_select_default_buttons.html"),
        artifact_dir: "tmp/browser_parity/html_select_default_buttons",
        render_opts: [forms: :static, system_font_discovery: false],
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1

    for name <- ["native.pdf", "chromium.pdf"] do
      pdf = File.read!(Path.join(stats.artifact_dir, name))
      assert {:ok, text} = NativeElixirPdfUtilities.Text.extract(pdf)

      assert String.replace(text, ~r/\s/u, "") ==
               "DEFAULTAutoDEFAULTButtonDEFAULTPlainDEFAULTImplicitLater" <>
                 "DEFAULTDisabledLaterDEFAULTOtherDEFAULTOwnLater"
    end
  end
end
