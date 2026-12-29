defmodule NativeElixirPdfUtilities.PdfPageGeometryTest do
  use ExUnit.Case, async: false

  alias NativeElixirPdfUtilities.{Info, Limits, Merge, Render, Split, Stamp, Text, Transform}
  alias NativeElixirPdfUtilities.Pdf.{IncrementalWriter, Reader}

  test "page rebuilds reject invalid dimensions, scale and crop before writing" do
    for {page, property} <- [
          {%{"MediaBox" => [0, 0, 0, 100]}, "MediaBox"},
          {%{"MediaBox" => [10, 20, 9, 100]}, "MediaBox"},
          {%{"CropBox" => [0, 20, 70, 20]}, "CropBox"},
          {%{"CropBox" => [100, 0, 200, 100]}, "effective page box"},
          {%{"CropBox" => false}, "CropBox"},
          {%{"Rotate" => false}, "Rotate"},
          {%{"UserUnit" => 0}, "UserUnit"}
        ] do
      input = document(page)

      for result <- [
            Merge.merge([input]),
            Transform.pick_pages(input, [1]),
            Transform.rotate_pages(input, 90),
            Split.by_page(input),
            Render.page(input, 1)
          ] do
        assert {:error, {:invalid_pdf_input, diagnostic}} = result
        assert diagnostic.reason == :invalid_pdf_input
        assert diagnostic.stage in [:page_tree, :geometry]
        assert diagnostic.message =~ property
        refute diagnostic.message =~ "stamp"
        assert diagnostic.source in ["page 1", "page 3"]
      end
    end
  end

  test "an explicit false rotation is invalid in readers as well as rebuilds" do
    input = document(%{"Rotate" => false})

    for result <- [Info.page_sizes(input), Text.extract_spans(input), Stamp.text(input, "Mark")] do
      assert {:error, {:invalid_pdf_input, diagnostic}} = result
      assert diagnostic.source == "page 1"
      assert diagnostic.message =~ "Rotate"
    end
  end

  test "null entries preserve inherited geometry and rebuilding retains the authored crop" do
    parent = %{"MediaBox" => [0, 0, 100, 60], "Rotate" => -90, "CropBox" => [-10, 10, 80, 70]}

    for null <- [nil, {:ref, {4, 0}}] do
      input =
        document(
          %{"MediaBox" => null, "CropBox" => null, "Rotate" => null, "UserUnit" => 2},
          parent
        )

      assert {:ok, merged} = Merge.merge([input])
      assert {:ok, selected} = Transform.pick_pages(input, [1])

      for candidate <- [input, merged, selected] do
        assert {:ok, [%{width: 120.0, height: 200.0, rotation: 270}]} = Info.page_sizes(candidate)

        assert {:ok, %{pages: [%{rotation: 270, media_box: [0, 0, 100, 60]}]}} =
                 Text.extract_spans(candidate)

        assert {:ok, %{width: 100, height: 160}} =
                 Render.page(candidate, 1, dpi: 72, format: :rgba)

        assert {:ok, %{pages: [page]}} = Reader.read_validated(candidate)
        assert page.crop_box == parent["CropBox"]
      end
    end
  end

  test "physical extents are bounded after applying UserUnit" do
    previous = Limits.effective()
    on_exit(fn -> Limits.install(previous) end)
    input = document(%{"UserUnit" => 2})
    Limits.install(%{previous | max_numeric_magnitude: 200})
    assert {:ok, [%{width: 200.0, height: 120.0}]} = Info.page_sizes(input)
    Limits.install(%{previous | max_numeric_magnitude: 199})

    for result <- [
          Info.page_sizes(input),
          Render.page(input, 1),
          Transform.pick_pages(input, [1])
        ] do
      assert {:error, {:invalid_pdf_input, diagnostic}} = result
      assert diagnostic.message =~ "max_numeric_magnitude"
    end
  end

  test "an unrepresentable inverse scale is rejected only where normalization is needed" do
    input = document(%{"UserUnit" => 1.0e-320})
    assert {:ok, [%{width: width, height: height}]} = Info.page_sizes(input)
    assert width > 0 and height > 0
    assert {:error, {:invalid_pdf_input, diagnostic}} = Stamp.text(input, "Mark")
    assert diagnostic.stage == :geometry and diagnostic.source == "page 1"
    assert diagnostic.message =~ "stamping geometry"
    assert diagnostic.message =~ "unrepresentable page geometry"

    assert {:error, {:invalid_pdf_input, preview}} = Render.page(input, 1)
    assert preview.message =~ "unrepresentable page geometry"
    refute preview.message =~ "stamp"
  end

  test "reference limits survive inherited and physical page value resolution" do
    previous = Limits.effective()
    on_exit(fn -> Limits.install(previous) end)

    chain =
      Enum.map(4..15, fn id -> {id, 0, {:value, {:ref, {id + 1, 0}}}} end) ++
        [{16, 0, {:value, nil}}]

    rotate = document(%{"Rotate" => {:ref, {4, 0}}}, %{}, chain)
    unit = document(%{"UserUnit" => {:ref, {4, 0}}}, %{}, chain)
    Limits.install(%{previous | max_depth: 8})

    for result <- [Info.page_sizes(rotate), Info.page_sizes(unit), Render.page(unit, 1)] do
      assert {:error, {:resource_limit_exceeded, diagnostic}} = result
      assert diagnostic.stage == :limits
      assert diagnostic.message =~ "depth"
    end
  end

  defp document(page, inherited \\ %{}, extra \\ [{4, 0, {:value, nil}}]) do
    parent = %{
      "Type" => {:name, "Pages"},
      "Count" => 1,
      "Kids" => [{:ref, {3, 0}}],
      "MediaBox" => [0, 0, 100, 60]
    }

    child = %{"Type" => {:name, "Page"}, "Parent" => {:ref, {2, 0}}, "Resources" => %{}}

    objects =
      [
        {1, 0, {:value, %{"Type" => {:name, "Catalog"}, "Pages" => {:ref, {2, 0}}}}},
        {2, 0, {:value, Map.merge(parent, inherited)}},
        {3, 0, {:value, Map.merge(child, page)}}
      ] ++ extra

    assert {:ok, pdf} =
             IncrementalWriter.write_document("%PDF-1.7\n", %{"Root" => {:ref, {1, 0}}}, objects)

    pdf
  end
end
