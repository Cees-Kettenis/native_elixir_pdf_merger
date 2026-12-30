defmodule NativeElixirPdfUtilities.HtmlToPdf.SelectDefaultButtonsTest do
  use ExUnit.Case, async: true
  alias NativeElixirPdfUtilities.{HtmlToPdf, Text}
  alias NativeElixirPdfUtilities.HtmlToPdf.HtmlParser
  alias NativeElixirPdfUtilities.Validators.HtmlFormValidator

  # HTML §4.10.6 bars non-submit buttons from validation. Chromium currently
  # matches :valid on the Auto button, so only :default is compared in parity.
  test "the internal button leaves printed submit instructions on the real default" do
    for inner <- [
          "<button><selectedcontent></selectedcontent></button>",
          "<button type=button><selectedcontent></selectedcontent></button>",
          ""
        ] do
      html = """
      <style>
        select { appearance:base-select }
        button:default + span::before { content:"DEFAULT " }
        form:has(select > button:valid) span::after { content:" VALID" }
        form:has(select > button:invalid) span::after { content:" INVALID" }
      </style>
      <form><select>#{inner}<option>First</option></select><button type=submit>Submit</button><span>Next</span></form>
      """

      assert {:ok, pdf} = HtmlToPdf.render(html, forms: :static)
      assert {:ok, text} = Text.extract(pdf)
      assert String.replace(text, ~r/\s/u, "") == "First▼SubmitDEFAULTNext"
    end
  end

  test "only explicit submit buttons directly under select validate and take the default" do
    for {attrs, submit} <- [{"", false}, {"type=unknown", false}, {"type=SuBmIt", true}] do
      html = "<form><select><button #{attrs}></button></select><button></button></form>"
      assert {:ok, dom} = HtmlParser.parse_detailed(html)

      [%{children: [%{children: [inner]}, outer]}] =
        HtmlFormValidator.prepare_initial_nodes(dom.children)

      assert inner._initial_form_state.default_button == submit
      assert inner._initial_form_state.constraint_validation.will_validate == submit
      assert outer._initial_form_state.default_button == not submit
      assert outer._initial_form_state.constraint_validation.will_validate
    end
  end

  test "a select ancestor does not bar an Auto button with a different parent" do
    html = "<form><select><div><button></button></div></select><button></button></form>"
    assert {:ok, dom} = HtmlParser.parse_detailed(html)

    [%{children: [%{children: [%{children: [inner]}]}, outer]}] =
      HtmlFormValidator.prepare_initial_nodes(dom.children)

    assert inner._initial_form_state.default_button
    assert inner._initial_form_state.constraint_validation.will_validate
    refute outer._initial_form_state.default_button
  end

  test "ordinary Auto buttons submit alongside explicit submit buttons" do
    for {attrs, submit} <- [
          {"", true},
          {"type=unknown", true},
          {"type=reset", false},
          {"type=button", false},
          {"type=submit", true}
        ] do
      assert {:ok, dom} = HtmlParser.parse_detailed("<form><button #{attrs}></button></form>")
      [%{children: [button]}] = HtmlFormValidator.prepare_initial_nodes(dom.children)
      assert button._initial_form_state.default_button == submit
      assert button._initial_form_state.constraint_validation.will_validate == submit
    end
  end

  test "a disabled submit keeps its external owner's default but is barred from validation" do
    html =
      "<form><button disabled form=other></button><button></button></form><form id=other><button></button></form>"

    assert {:ok, dom} = HtmlParser.parse_detailed(html)

    [%{children: [external, own]}, %{children: [later]}] =
      HtmlFormValidator.prepare_initial_nodes(dom.children)

    assert external._initial_form_state.default_button
    refute external._initial_form_state.constraint_validation.will_validate
    assert own._initial_form_state.default_button
    refute later._initial_form_state.default_button
    assert later._initial_form_state.constraint_validation.will_validate
  end
end
