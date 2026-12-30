defmodule NativeElixirPdfUtilities.HtmlToPdf.SvgImageUrlQueryTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.{HtmlToPdf, Limits, Render}

  @url "https://example.invalid/icon.svg"
  @first @url <> "?v=1"
  @second @url <> "?v=2.png"

  test "mapped and resolved SVG versions paint distinct image and background pixels" do
    assets = %{@first => {:bytes, svg("red")}, @second => {:bytes, svg("blue")}}
    html = images(@first, @second)

    expected =
      pixels(images("red.svg", "blue.svg"),
        assets: %{"red.svg" => {:bytes, svg("red")}, "blue.svg" => {:bytes, svg("blue")}}
      )

    assert binary_part(expected, 0, 4) == <<255, 0, 0, 255>>
    assert binary_part(expected, 12 * 48 * 4, 4) == <<0, 0, 255, 255>>
    assert binary_part(expected, 24 * 48 * 4, 4) == <<255, 0, 0, 255>>
    assert pixels(html, assets: assets) == expected

    caller = self()

    resolver = fn request ->
      send(caller, request)
      {:bytes, bytes} = Map.fetch!(assets, request.reference)
      {:ok, bytes}
    end

    assert pixels(html, asset_resolver: resolver) == expected
    assert_received %{reference: @first, kind: :image}
    assert_received %{reference: @second, kind: :image}
    assert_received %{reference: @first, kind: :background_image}
  end

  @tag :tmp_dir
  test "child images still require local authorization before MIME detection", %{tmp_dir: root} do
    child = Path.join(root, "child.html")
    File.write!(Path.join(root, "icon.svg"), svg("red"))

    frame =
      "<iframe style='display:block;border:0;width:48px;height:48px' src='child.html'></iframe>"

    File.write!(child, "<img src='icon.svg'>")
    expected = pixels(frame, base_url: root)
    assert :binary.match(expected, <<255, 0, 0, 255>>) != :nomatch
    File.write!(child, "<img src='icon.svg?v=1'>")
    assert pixels(frame, base_url: root) == expected

    File.write!(child, "<img src='#{@first}'>")

    assert {:error, {:resource_denied, diagnostic}} =
             HtmlToPdf.render(frame, base_url: root, assets: %{@first => {:bytes, svg("red")}})

    assert diagnostic.source == @first
    assert diagnostic.stage == :resource
  end

  test "a query cannot grant a mapping or supply a missing SVG suffix" do
    assert {:error, {:invalid_document, %{stage: :asset, source: @first}}} =
             HtmlToPdf.render("<img src='#{@first}'>", assets: %{@url => {:bytes, svg("red")}})

    url = "https://example.invalid/icon?name=icon.svg"

    assert {:error, {:invalid_document, %{stage: :style, source: ^url}}} =
             HtmlToPdf.render("<img src='#{url}'>", assets: %{url => {:bytes, svg("red")}})
  end

  test "versioned SVGs retain XML validation and raster dimension limits" do
    html = "<img src='#{@first}'>"

    assert {:error, {:invalid_document, malformed}} =
             HtmlToPdf.render(html, assets: %{@first => {:bytes, "<svg"}})

    assert malformed.stage == :style
    assert malformed.message =~ "SVG XML is malformed"

    svg = "<svg width='#{Limits.get(:max_raster_dimension) + 1}' height='16'/>"

    assert {:error, {:resource_limit_exceeded, oversized}} =
             HtmlToPdf.render(html, assets: %{@first => {:bytes, svg}})

    assert oversized.stage == :limits
    assert oversized.message =~ "max_raster_dimension"
  end

  defp images(first, second) do
    """
    <img style="display:block" src="#{first}">
    <img style="display:block" src="#{second}">
    <div style="width:16px;height:16px;background-image:url(#{first})"></div>
    """
  end

  defp svg(color) do
    ~s|<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><rect width="16" height="16" fill="#{color}"/></svg>|
  end

  defp pixels(html, opts) do
    assert {:ok, pdf} =
             HtmlToPdf.render(
               html,
               opts ++ [page_size: {48, 48}, margin: 0, system_font_discovery: false]
             )

    assert {:ok, image} = Render.page(pdf, 1, dpi: 72, format: :rgba)
    image.data
  end
end
