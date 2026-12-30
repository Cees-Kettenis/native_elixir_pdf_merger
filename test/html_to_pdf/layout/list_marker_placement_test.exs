defmodule NativeElixirPdfUtilities.HtmlToPdf.ListMarkerPlacementTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.{HtmlToPdf, Text}

  @tag :tmp_dir
  test "preserved breaks and attribute labels render through both HTML APIs", %{tmp_dir: dir} do
    input = Path.join(dir, "list.html")
    output = Path.join(dir, "list.pdf")
    File.write!(output, "previous")

    for html <- [
          ~S|<style>li::marker{white-space:pre;content:'a\A b'}</style><ol><li>Y</li></ol>|,
          ~S|<style>li::marker{content:attr(data-label)}</style><ul><li style="white-space:pre" data-label="a&#10;b">Y</li></ul>|
        ] do
      assert {:ok, pdf} = HtmlToPdf.render(html)
      File.write!(input, html)
      assert :ok = HtmlToPdf.render_file(input, output)

      for result <- [pdf, File.read!(output)] do
        assert {:ok, %{pages: [%{spans: spans}]}} = Text.extract_spans(result)
        assert [%{text: "a"} = a, %{text: "b"} = b, %{text: "Y"} = item] = spans
        assert_in_delta a.x, b.x, 0.01
        assert_in_delta b.end_x, item.x, 0.01
        assert_in_delta a.y, item.y, 0.01
        assert b.y > a.y
      end
    end

    previous = File.read!(output)
    File.write!(input, "<style>li{counter-set:list-item 1 2}</style><ol><li>Y</li></ol>")
    assert {:error, {:invalid_css, %{stage: :css}}} = HtmlToPdf.render_file(input, output)
    assert File.read!(output) == previous
  end

  test "terminal breaks add no width and empty markers paint no number" do
    for label <- ["a", ~S|a\A|] do
      assert [%{text: "a"} = a, %{text: "Y"} = item] = marker_spans(label)
      assert_in_delta a.end_x, item.x, 0.01
    end

    for label <- ["", ~S|\A|], do: assert([%{text: "Y"}] = marker_spans(label))
  end

  test "inside markers keep their breaks in the item flow" do
    html =
      ~S|<style>li::marker{white-space:pre;content:'a\A b'}</style><ol style="list-style-position:inside"><li>Y</li></ol>|

    assert {:ok, pdf} = HtmlToPdf.render(html)
    assert Text.extract(pdf) == {:ok, "a\nbY"}
  end

  test "RTL markers align to the resolved edge of a centered item" do
    html = ~S"""
    <style>
    @page {size:320px 320px;margin:0} body, ol {margin:0}
    li {width:80px;margin:auto}
    li:first-child::marker {content:"X "}
    li:last-child::marker {white-space:pre;content:"a\A BB"}
    </style>
    <ol dir="rtl"><li>Y</li><li>Z</li></ol>
    """

    assert {:ok, pdf} = HtmlToPdf.render(html)
    assert {:ok, %{pages: [%{spans: spans}]}} = Text.extract_spans(pdf)
    by_text = Map.new(spans, &{&1.text, &1})
    # The 60pt item is centered in the 210pt content area.
    assert_in_delta by_text["Y"].end_x, 135, 0.01
    assert_in_delta by_text["X"].x, 138.814, 0.01
    assert_in_delta by_text["BB"].x, 135, 0.01
    assert_in_delta by_text["a"].end_x, by_text["BB"].end_x, 0.01
    assert_in_delta by_text["a"].y, by_text["Z"].y, 0.01
  end

  test "logical defaults follow CSS direction before physical and logical overrides" do
    html = """
    <style>
    @page {size:320px 320px;margin:0} body, ol, dl {margin:0}
    ol, dl {direction:rtl}
    </style>
    <ol style="padding-left:8px"><li>A</li></ol>
    <ol style="padding-inline-start:60px"><li>B</li></ol>
    <ol style="padding-right:56px"><li>C</li></ol>
    <ol style="padding-right:0;padding-right:revert"><li>D</li></ol>
    <ol style="list-style-position:inside"><li>H</li></ol>
    <dl><dt>Term</dt><dd>E</dd><dd style="margin-inline-start:48px">F</dd><dd dir="ltr">G</dd></dl>
    """

    assert {:ok, pdf} = HtmlToPdf.render(html)
    assert {:ok, %{pages: [%{spans: spans}]}} = Text.extract_spans(pdf)
    by_text = Map.new(spans, &{&1.text, &1})

    for {name, edge} <- [{"A", 210}, {"B", 195}, {"C", 198}, {"D", 210}, {"E", 210}, {"F", 204}] do
      assert_in_delta by_text[name].end_x, edge, 0.02
    end

    assert_in_delta by_text["G"].x, 30, 0.01
    assert by_text["H"].end_x < by_text["."].x
    assert_in_delta by_text["1"].end_x, 210, 0.01
  end

  test "nested unordered lists inherit the start side and keep their distinct bullets" do
    html = """
    <style>@page {size:320px 320px;margin:0} body, ul {margin:0}</style>
    <ul dir="rtl"><li>A<ul><li>B</li></ul></li></ul>
    """

    assert {:ok, pdf} = HtmlToPdf.render(html)
    assert {:ok, %{pages: [%{spans: [disc, outer, circle, inner]}]}} = Text.extract_spans(pdf)
    assert {disc.text, outer.text, circle.text, inner.text} == {"•", "A", "◦", "B"}
    assert outer.end_x < disc.x and disc.end_x < 240
    assert inner.end_x < circle.x and circle.end_x < 210
    assert_in_delta disc.x - circle.x, 30, 0.01
  end

  test "narrow RTL pages keep every marker on the same line as its numbered item" do
    html = """
    <style>@page{size:112px 56px;margin:0}body,ol{margin:0;font:16px/24px 'DejaVu Sans'}</style>
    <ol dir="rtl" start="7"><li>A</li><li>B</li><li>C</li><li>D</li></ol>
    """

    assert {:ok, pdf} = HtmlToPdf.render(html)
    assert {:ok, %{pages: [first, second]}} = Text.extract_spans(pdf)

    for {page, expected} <- [
          {first, [{"7", "A"}, {"8", "B"}]},
          {second, [{"9", "C"}, {"10", "D"}]}
        ] do
      assert length(page.spans) == 6

      for {[number, dot, item], {ordinal, label}} <-
            Enum.zip(Enum.chunk_every(page.spans, 3), expected) do
        assert {number.text, dot.text, item.text} == {ordinal, ".", label}
        assert_in_delta item.end_x, 54, 0.01
        assert_in_delta dot.x, 57.814, 0.01
        assert_in_delta dot.end_x, number.x, 0.01
        assert number.end_x < 84
        assert_in_delta item.y, number.y, 0.01
      end
    end
  end

  defp marker_spans(label) do
    html = "<style>li::marker{white-space:pre;content:'#{label}'}</style><ol><li>Y</li></ol>"
    assert {:ok, pdf} = HtmlToPdf.render(html)
    assert {:ok, %{pages: [%{spans: spans}]}} = Text.extract_spans(pdf)
    spans
  end
end
