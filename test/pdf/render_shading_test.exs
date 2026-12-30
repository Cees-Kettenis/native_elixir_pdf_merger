defmodule NativeElixirPdfUtilities.RenderShadingTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.HtmlToPdf.PdfWriter
  alias NativeElixirPdfUtilities.Pdf.IncrementalWriter
  alias NativeElixirPdfUtilities.Render
  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare, ResourceBudget}
  alias NativeElixirPdfUtilities.Validators.ResourceBudgetValidator

  @ramp %{"FunctionType" => 2, "Domain" => [0, 1], "N" => 1}
  @clipped Map.merge(@ramp, %{"C0" => [-1], "C1" => [1], "Range" => [0, 1]})
  @axial %{
    "ShadingType" => 2,
    "Coords" => [5, 0, 15, 0],
    "ColorSpace" => {:name, "DeviceGray"},
    "Function" => @ramp
  }

  test "the writer's stitched gauge is clipped and shaded from top to bottom" do
    rect = %{
      type: :rect,
      x: 2,
      y: 0,
      width: 16,
      height: 20,
      fill_color: {0, 1, 0},
      stroke_color: nil,
      stroke_width: 0,
      border_radius: 0,
      gauge_gradient: [{1, 0, 0}, {0, 1, 0}, {0, 0, 1}, {0, 0, 0}]
    }

    assert {:ok, pdf} = PdfWriter.render([%{size: {20, 20}, boxes: [rect]}])
    assert {:ok, image} = Render.page(pdf, 1, dpi: 72, format: :rgba)
    assert pixel(image, 1, 10) == {255, 255, 255, 255}
    assert {r, _, 0, 255} = pixel(image, 8, 0)
    assert r > 200
    assert {0, g, _, 255} = pixel(image, 8, 4)
    assert g > 215
    assert {0, 0, b, 255} = pixel(image, 8, 10)
    assert b > 225
    assert {0, 0, b, 255} = pixel(image, 8, 19)
    assert b < 20
  end

  test "each shading charges its transformed bounding box" do
    shading = Map.put(@axial, "BBox", [0, 0, 5, 4])

    assert {{:ok, _}, 560} =
             ResourceBudget.measure_operation(:max_raster_work, fn ->
               render(shading, "2 0 0 2 0 0 cm /G sh /G sh")
             end)
  end

  test "axial shading clips the interpolated value and extends the clipped endpoints" do
    for {start, finish} <- [{-1, 1}, {1, -1}, {0, 1}] do
      ramp = %{@clipped | "C0" => [start], "C1" => [finish]}
      shading = Map.merge(@axial, %{"Function" => ramp, "Extend" => [true, true]})
      assert {:ok, image} = render(shading)

      for x <- 0..19 do
        t = min(1, max(0, (x + 0.5 - 5) / 10))
        expected = min(1, max(0, start + t * (finish - start)))
        assert {gray, gray, gray, 255} = pixel(image, x, 10)
        assert_in_delta gray, 255 * expected, 1
      end
    end
  end

  test "RGB channels enter and leave the unit range at independent positions" do
    ramp = %{@clipped | "C0" => [-1, 2, -1], "C1" => [1, -2, 2], "Range" => [0, 1, 0, 1, 0, 1]}
    shading = %{@axial | "ColorSpace" => {:name, "DeviceRGB"}, "Function" => ramp}
    assert {:ok, image} = render(shading)
    assert pixel(image, 6, 10) == {0, 255, 0, 255}
    assert {0, g, b, 255} = pixel(image, 9, 10)
    assert_in_delta g, 51, 1
    assert_in_delta b, 89, 1
    assert {r, 0, 255, 255} = pixel(image, 12, 10)
    assert_in_delta r, 128, 1
    assert elem(pixel(image, 15, 10), 3) == 0
  end

  test "stitched ramps map range crossings into each segment after reverse encoding" do
    stitch = %{
      "FunctionType" => 3,
      "Domain" => [0, 1],
      "Range" => [0, 1],
      "Functions" => [@clipped, Map.delete(@clipped, "Range")],
      "Bounds" => [0.6],
      "Encode" => [0, 1, 1, 0]
    }

    assert {:ok, image} = render(%{@axial | "Coords" => [0, 0, 20, 0], "Function" => stitch})

    for {x, expected} <- [{5, 0}, {8, 106}, {11, 234}, {12, 223}, {14, 96}, {16, 0}] do
      assert {gray, gray, gray, 255} = pixel(image, x, 10)
      assert_in_delta gray, expected, 1
    end
  end

  test "radial shading stays black through half its radius" do
    radial = %{
      @axial
      | "ShadingType" => 3,
        "Coords" => [10.5, 10.5, 0, 10.5, 10.5, 8],
        "Function" => @clipped
    }

    assert {:ok, image} = render(radial)
    assert pixel(image, 13, 9) == {0, 0, 0, 255}
    assert {gray, gray, gray, 255} = pixel(image, 16, 9)
    assert_in_delta gray, 128, 1
    assert elem(pixel(image, 19, 9), 3) == 0
  end

  test "both paints charge their extra stop and interpolation against the shared budgets" do
    pdf = fn ramp -> document(%{@axial | "Function" => ramp}, "/G sh /G sh", [0, 0, 20, 20]) end
    # Keep the byte and token counts identical. The first ramp only touches zero.
    flat = pdf.(%{@clipped | "C1" => [0]})
    clipped = pdf.(@clipped)

    for key <- [:max_entries, :max_work] do
      measure = fn data ->
        ResourceBudget.measure_operation(key, fn -> Render.page(data, 1) end)
      end

      assert {{:ok, _}, base} = measure.(flat)
      assert {{:ok, preview}, expanded} = measure.(clipped)
      # Work also includes the serialized SVG, whose generated IDs vary in length.
      if key == :max_entries, do: assert(expanded == base + 2), else: assert(expanded > base + 2)

      limited = fn allowance ->
        ResourceBudget.measure_operation(key, fn ->
          reserve = ResourceBudgetValidator.remaining(key) - allowance
          :ok = ResourceBudgetValidator.reserve(key, reserve, :limits)
          Render.page(clipped, 1)
        end)
      end

      assert {{:error, {:resource_limit_exceeded, %{message: message, operation: :page}}}, _} =
               limited.(base + 1)

      assert message =~ Atom.to_string(key)
      if key == :max_entries, do: assert({{:ok, ^preview}, _} = limited.(expanded))
    end
  end

  @tag :browser_parity
  test "a clipped PDF ramp matches Poppler and Chromium's black plateau" do
    # ISO 32000-1 §7.10, Tables 38 and 40. CSS Images 3 CRD 2023-12-18 §3.4
    # expresses the same result with an explicit black stop at 50%.
    shading = %{@axial | "Coords" => [0, 0, 192, 0], "Function" => @clipped}
    pdf = document(shading, "/G sh", [0, 0, 192, 24])

    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/preview_shading_range.html"),
        native_renderer: fn _, _ -> {:ok, pdf} end,
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert stats.page_count == 1
    assert {:ok, png} = Render.page(pdf, 1, dpi: 72)

    for engine <- ["native", "chromium"] do
      reference = PdfVisualCompare.read_ppm!(Path.join(stats.artifact_dir, engine <> "-1.ppm"))
      assert :binary.at(reference.pixels, 48 * 3) == 0
      assert_in_delta :binary.at(reference.pixels, 144 * 3), 128, 3
      PdfVisualCompare.assert_preview!(png, reference)
    end
  end

  test "non-extended axial and radial shadings stop at the declared boundaries" do
    assert {:ok, image} = render(@axial)
    assert {gray, gray, gray, 255} = pixel(image, 5, 0)
    assert gray in 10..16
    for x <- [1, 19], do: assert(elem(pixel(image, x, 0), 3) == 0)

    radial = %{@axial | "ShadingType" => 3, "Coords" => [10, 10, 0, 10, 10, 8]}
    assert {:ok, image} = render(radial)
    assert {gray, gray, gray, 255} = pixel(image, 10, 10)
    assert gray in 19..26
    assert elem(pixel(image, 0, 10), 3) == 0
  end

  test "reverse encoding, endpoint extension and local shading bounds are independent" do
    stitch = %{
      "FunctionType" => 3,
      "Domain" => [0, 1],
      "Functions" => [@ramp],
      "Bounds" => [],
      "Encode" => [1, 0]
    }

    assert {:ok, image} =
             render(
               Map.merge(@axial, %{
                 "Function" => stitch,
                 "BBox" => [2, 0, 18, 20],
                 "Extend" => [true, true]
               })
             )

    assert elem(pixel(image, 1, 0), 3) == 0
    assert pixel(image, 3, 0) == {255, 255, 255, 255}
    assert pixel(image, 16, 0) == {0, 0, 0, 255}
  end

  test "invalid operands and unsupported shadings return a page diagnostic" do
    bad = %{
      "FunctionType" => 3,
      "Domain" => [0, 1],
      "Functions" => [@ramp, @ramp],
      "Bounds" => [2],
      "Encode" => [0, 1, 0, 1]
    }

    for {shading, content, reason} <- [
          {@axial, "sh", :invalid_pdf_input},
          {@axial, "/Missing sh", :invalid_pdf_input},
          {%{@axial | "Function" => bad}, "/G sh", :unsupported_pdf_feature},
          {put_in(@axial, ["Function", "N"], 2), "/G sh", :unsupported_pdf_feature},
          {put_in(@axial, ["Function", "Range"], [0.1, 1]), "/G sh", :unsupported_pdf_feature},
          {%{@axial | "ShadingType" => 4}, "/G sh", :unsupported_pdf_feature},
          {%{@axial | "Coords" => [0, 0, 0, 0]}, "/G sh", :unsupported_pdf_feature}
        ] do
      assert {:error, {^reason, %{source: "page 1", message: message, reason: ^reason}}} =
               render(shading, content)

      assert message != ""
    end
  end

  defp pixel(image, x, y) do
    <<r, g, b, a>> = binary_part(image.data, (y * image.width + x) * 4, 4)
    {r, g, b, a}
  end

  defp render(shading, content \\ "/G sh") do
    pdf = document(shading, content, [0, 0, 20, 20])
    Render.page(pdf, 1, dpi: 72, format: :rgba, background: :transparent)
  end

  defp document(shading, content, box) do
    page = %{
      "Type" => {:name, "Page"},
      "Parent" => {:ref, {2, 0}},
      "MediaBox" => box,
      "Resources" => %{"Shading" => %{"G" => {:ref, {5, 0}}}},
      "Contents" => {:ref, {4, 0}}
    }

    assert {:ok, pdf} =
             IncrementalWriter.write_document("%PDF-1.7\n", %{"Root" => {:ref, {1, 0}}}, [
               {1, 0, {:value, %{"Type" => {:name, "Catalog"}, "Pages" => {:ref, {2, 0}}}}},
               {2, 0,
                {:value, %{"Type" => {:name, "Pages"}, "Kids" => [{:ref, {3, 0}}], "Count" => 1}}},
               {3, 0, {:value, page}},
               {4, 0, {:stream, %{}, content}},
               {5, 0, {:value, shading}}
             ])

    pdf
  end
end
