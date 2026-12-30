defmodule NativeElixirPdfUtilities.HtmlToPdf.GaugeDirectionTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.{Forms, HtmlToPdf}
  alias NativeElixirPdfUtilities.HtmlToPdf.{HtmlParser, Layout, Pagination, RangeArtwork, Style}
  alias NativeElixirPdfUtilities.TestSupport.Paths

  test "native fills snap the moving edge and start at the resolved inline start" do
    html = File.read!(Paths.fixture("html_to_pdf/browser_parity/html_gauge_direction.html"))
    assert {:ok, pdf} = HtmlToPdf.render(html, forms: :static, compress_streams: false)

    # A 200px track spans 15..165pt. The meter has a 0.75pt inset on each side.
    assert pdf =~ "127.5 314.25 36.75 7.5 re W n"
    assert pdf =~ "127.5 289.5 37.5 9 re W n"
    assert pdf =~ "127.5 267 37.5 6 re W n"
    assert pdf =~ "15.75 98.25 37.5 7.5 re W n"
    assert pdf =~ "15 73.5 37.5 9 re W n"
    assert pdf =~ "15 51 37.5 6 re W n"
  end

  test "CSS direction overrides the host direction for primitive gauges" do
    for tag <- ["progress", "meter"] do
      html = """
      <#{tag} dir="ltr" value=".25" style="direction:rtl;appearance:none;width:200px;height:24px"></#{tag}>
      """

      assert {:ok, pdf} = HtmlToPdf.render(html, margin: 0, compress_streams: false)
      assert pdf =~ ~r/112\.5 [\d.]+ 37\.5 [\d.]+ re W n/
    end
  end

  test "range positions and ticks follow direction without changing the rounded value" do
    for {dir, thumb_left, tick_left} <- [{"rtl", 55.5, 115.5}, {"ltr", 82.5, 33.0}] do
      html = """
      <input type="range" dir="#{dir}" disabled name="level" min="0" step="20" value="50"
             list="marks" style="display:block;width:200px;height:24px;margin:0">
      <datalist id="marks"><option value="20"></option></datalist>
      """

      assert {:ok, pdf} = HtmlToPdf.render(html, forms: :interactive)
      assert {:ok, [%{name: "level", value: "60", read_only: true}]} = Forms.fields(pdf)
      assert {:ok, dom} = HtmlParser.parse_detailed(html)
      assert {:ok, styled} = Style.compute_detailed(dom)
      assert {:ok, layout} = Layout.layout(styled)
      assert {:ok, [page]} = Pagination.paginate(layout)

      [track, thumb, tick] =
        for role <- [:range_track, :range_thumb, :range_tick] do
          box = Enum.find(page.boxes, &(Map.get(&1, :role) == role))
          RangeArtwork.snap_box(box, elem(page.size, 1))
        end

      origin = track.x - 0.75
      assert thumb.x - origin == thumb_left + 0.375
      assert tick.x - origin == tick_left
    end
  end
end
