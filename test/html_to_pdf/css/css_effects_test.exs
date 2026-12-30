defmodule NativeElixirPdfUtilities.HtmlToPdf.CssEffectsTest do
  use ExUnit.Case, async: true
  alias NativeElixirPdfUtilities.{HtmlToPdf, Text}
  alias NativeElixirPdfUtilities.Validators.CssEffectsValidator

  test "filter functions retain order, dimensions, percentages and selected colors" do
    assert {:ok, style} =
             CssEffectsValidator.prepare(
               %{},
               "filter",
               "brightness(50%) contrast(2) grayscale(.2) invert() opacity(.5) saturate(2) sepia(20%) hue-rotate(90deg) blur(2px) drop-shadow(1px 2px 3px red)"
             )

    assert length(style.css_filter) == 10
    assert {"brightness", 0.5} = hd(style.css_filter)
    assert CssEffectsValidator.valid_style?(style)

    for source <- [
          "blur(-1px)",
          "blur(20%)",
          "brightness(-1)",
          "hue-rotate(1px)",
          "foo(1)",
          "blur(",
          "drop-shadow(1px)",
          "url(https://example.com/f.svg)"
        ] do
      assert :error = CssEffectsValidator.prepare(%{}, "filter", source)
    end

    assert {:ok, %{css_filter: [{"url", "local"}]}} =
             CssEffectsValidator.prepare(%{}, "filter", "url(#local)")

    assert {:ok, %{css_backdrop_filter: []}} =
             CssEffectsValidator.prepare(%{}, "backdrop-filter", "none")
  end

  test "HTML filters paint selected source outlines and retain searchable logical text" do
    html =
      "<style>html,body{margin:0;font:12pt/18pt DejaVu Sans}div{width:80pt;height:45pt;background:red;filter:blur(1px) invert(1)}</style><div>Filtered ink</div>"

    assert {:ok, pdf} =
             HtmlToPdf.render(html,
               margin: 0,
               page_size: {180, 120},
               system_font_discovery: false
             )

    assert pdf =~ "/Subtype /Image"
    assert {:ok, text} = Text.extract(pdf)
    assert text =~ "Filtered ink"
  end

  test "filter channels follow independent Filter Effects scalar vectors" do
    # Filter Effects 1, 2018-12-18, filter functions: encoded-sRGB channel formulas.
    alias NativeElixirPdfUtilities.HtmlToPdf.CssEffectScene

    box = %{
      type: :rect,
      x: 0.0,
      y: 0.0,
      width: 9.0,
      height: 9.0,
      fill_color: {0.8, 0.4, 0.2},
      stroke_color: nil,
      stroke_width: 0.0,
      border_radius: 0.0
    }

    effect = %{definitions: "", color: {0, 0, 0}}
    region = %{x: 0.0, y: 0.0, width: 9.0, height: 9.0}

    for {operation, expected} <- [
          {{"invert", 1.0}, {51, 153, 204}},
          {{"brightness", 0.5}, {102, 51, 26}},
          {{"contrast", 0.5}, {166, 115, 89}},
          {{"saturate", 0.0}, {120, 120, 120}},
          {{"grayscale", 1.0}, {120, 120, 120}},
          {{"sepia", 1.0}, {168, 149, 116}},
          {{"hue-rotate", 0.0}, {204, 102, 51}},
          {{"opacity", 0.5}, {204, 102, 51}}
        ] do
      assert {:ok, %{image: image}} =
               CssEffectScene.render([box], region, [operation], effect, {9, 9})

      center = div(image.height_px, 2) * image.width_px + div(image.width_px, 2)
      <<r, g, b>> = binary_part(image.data, center * 3, 3)
      {er, eg, eb} = expected

      assert abs(r - er) <= 2 and abs(g - eg) <= 2 and abs(b - eb) <= 2,
             inspect({operation, {r, g, b}, expected})

      if elem(operation, 0) == "opacity",
        do: assert(abs(:binary.at(image.alpha_data, center) - 128) <= 1)
    end
  end

  test "owned referenced filter graphs resolve without acquiring another tree scope" do
    html =
      "<svg width='1' height='1'><defs><filter id='gray'><feColorMatrix type='saturate' values='0'/></filter></defs></svg><div style='filter:url(#gray);width:45pt;height:24pt;background:red'>Graph</div>"

    assert {:ok, pdf} = HtmlToPdf.render(html, system_font_discovery: false)
    assert pdf =~ "/Subtype /Image"
    assert {:ok, text} = Text.extract(pdf)
    assert text =~ "Graph"

    assert {:error, {:unsupported_html, diagnostic}} =
             HtmlToPdf.render("<div style='filter:url(#missing)'>Missing</div>")

    assert diagnostic.source == "filter url(#missing)"
  end

  test "backdrop sampling and unsupported mutable controls return bounded native results" do
    assert {:ok, pdf} =
             HtmlToPdf.render(
               "<div style='background:red;width:80pt;height:30pt;position:relative'><span style='backdrop-filter:invert(1);display:block;width:40pt;height:20pt'>Sample</span></div>"
             )

    assert pdf =~ "/Subtype /Image"

    assert {:error, {:unsupported_html, diagnostic}} =
             HtmlToPdf.render("<div style='filter:blur(1px)'><input value='Mutable'></div>")

    assert diagnostic.source == "filter controls"
    assert diagnostic.message =~ "forms: :static"

    assert {:ok, _} =
             HtmlToPdf.render("<div style='filter:blur(1px)'><input value='Static'></div>",
               forms: :static
             )
  end
end

defmodule NativeElixirPdfUtilities.HtmlToPdf.CssEffectsGlobalStateTest do
  use ExUnit.Case, async: false
  alias NativeElixirPdfUtilities.{HtmlToPdf, Limits}
  alias NativeElixirPdfUtilities.Validators.{CssProjectionValidator, SvgValidator}

  setup do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    %{limits: limits}
  end

  test "generated SVG limits name the originating CSS effect", %{limits: limits} do
    for {property, value, source} <- [
          {"box-shadow", "2pt 2pt 4pt red", "CSS box-shadow"},
          {"text-shadow", "2pt 2pt 4pt red", "CSS text-shadow"},
          {"filter", "blur(1pt)", "CSS filter"},
          {"backdrop-filter", "invert(1)", "CSS backdrop-filter"},
          {"clip-path", "inset(0 50% 0 0)", "CSS clip-path"},
          {"mask-image", "linear-gradient(red,blue)", "CSS mask"},
          {"transform", "perspective(180pt) rotateY(20deg)", "CSS 3D transform"}
        ] do
      html = "<div style='width:20pt;height:20pt;background:red;#{property}:#{value}'>X</div>"
      Limits.install(%{limits | max_raster_pixels: 1})

      assert {:error, {:resource_limit_exceeded, diagnostic}} =
               HtmlToPdf.render(html, system_font_discovery: false)

      assert diagnostic.stage == :limits and diagnostic.reason == :resource_limit_exceeded
      assert diagnostic.source == source and diagnostic.operation == :rasterize
      assert diagnostic.message =~ source and diagnostic.message =~ "SVG"
      assert diagnostic.message =~ "max_raster_pixels"

      Limits.install(limits)
      assert {:ok, _} = HtmlToPdf.render(html, system_font_discovery: false)
    end
  end

  test "projection canvas limits identify the transform after texture conversion", %{
    limits: limits
  } do
    region = %{x: 0, y: 0, width: 3, height: 3}
    limits = %{limits | svg_raster_scale: 1}

    for {key, amount} <- [max_raster_pixels: 16, max_decoded_bytes: 64, max_raster_work: 64] do
      Limits.install(Map.put(limits, key, amount - 1))

      assert {:error, {:resource_limit_exceeded, diagnostic}} =
               CssProjectionValidator.canvas(region, 1)

      assert diagnostic.stage == :limits and diagnostic.source == "CSS 3D transform"
      assert diagnostic.message =~ Atom.to_string(key)
      refute diagnostic.message =~ "SVG"

      Limits.install(Map.put(limits, key, amount))
      assert {:ok, {4, 4}} = CssProjectionValidator.canvas(region, 1)
    end
  end

  test "generated SVG diagnostics preserve converter details and nested asset locations" do
    error = SvgValidator.conversion_result({:error, :invalid_data})
    assert {:error, {:invalid_document, original}} = error

    assert {:error, {:invalid_document, diagnostic}} =
             SvgValidator.generated_svg_error(error, "CSS filter")

    assert diagnostic.stage == original.stage and diagnostic.source == "CSS filter"
    assert diagnostic.message =~ original.message
    specific = {:error, {:invalid_document, %{original | source: "tile.png"}}}
    assert SvgValidator.generated_svg_error(specific, "CSS filter") == specific
  end
end
