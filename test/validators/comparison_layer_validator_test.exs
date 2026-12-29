defmodule NativeElixirPdfUtilities.Validators.ComparisonLayerValidatorTest do
  use ExUnit.Case, async: false

  alias NativeElixirPdfUtilities.Limits
  alias NativeElixirPdfUtilities.Validators.{ComparisonLayerValidator, PdfValidator}

  @ref {:ref, {1, 0}}
  @other {:ref, {2, 0}}
  @array {:ref, {3, 0}}
  @membership %{"Type" => {:name, "OCMD"}}

  defp context(config) do
    group = %{"Type" => {:name, "OCG"}}

    %{
      document: %{
        objects: %{
          {1, 0} => %{value: group},
          {2, 0} => %{value: Map.put(group, "Intent", {:name, "Design"})},
          {3, 0} => %{value: [nil, @ref, @other, {:ref, {9, 0}}]}
        }
      },
      catalog: %{"OCProperties" => %{"OCGs" => [@ref, @other], "D" => config}}
    }
  end

  test "intent filters group membership and deleted entries have no effect" do
    context = context(%{"OFF" => [@ref, @other]})
    doc = context.document
    layers = ComparisonLayerValidator.prepare(context)
    assert ComparisonLayerValidator.visible?(doc, layers, @other)
    refute ComparisonLayerValidator.visible?(doc, layers, Map.put(@membership, "OCGs", @array))
    assert ComparisonLayerValidator.visible?(doc, layers, @membership)
    assert ComparisonLayerValidator.visible?(doc, layers, Map.put(@membership, "OCGs", [@other]))

    for intent <- [{:name, "All"}, [{:name, "Design"}, {:name, "View"}]] do
      layers = ComparisonLayerValidator.prepare(context(%{"Intent" => intent, "OFF" => [@other]}))
      refute ComparisonLayerValidator.visible?(doc, layers, @other)
    end
  end

  test "invalid defaults, rules, memberships and expressions require review" do
    for config <- [
          %{"ON" => [@ref], "OFF" => [@ref]},
          %{"Intent" => 1},
          %{"AS" => [%{}]},
          %{"AS" => [%{"Event" => {:name, "View"}, "OCGs" => 2}]}
        ] do
      assert ComparisonLayerValidator.prepare(context(config)) == %{}
    end

    context = context(%{})
    layers = ComparisonLayerValidator.prepare(context)

    for entries <- [
          %{"OCGs" => [@ref], "P" => {:name, "Other"}},
          %{"OCGs" => [4]},
          %{"VE" => [{:name, "Not"}, @ref, @ref]},
          %{"VE" => [{:name, "And"}, @other]},
          %{"VE" => [{:name, "Or"}, 4]},
          %{"VE" => []}
        ] do
      assert :unknown ==
               ComparisonLayerValidator.visible?(
                 context.document,
                 layers,
                 Map.merge(@membership, entries)
               )
    end
  end

  test "cyclic expressions, repeated branches and indirect lookups obey the shared reader limits" do
    original = Limits.effective()
    on_exit(fn -> Limits.install(original) end)
    doc = context(%{}).document
    layers = %{@ref => true}
    cycle = put_in(doc, [:objects, {3, 0}, :value], [{:name, "Not"}, @array])
    expression = Map.put(@membership, "VE", @array)
    Limits.install(%{original | max_depth: 5})

    assert {:error, {:resource_limit_exceeded, _}} =
             PdfValidator.with_reader_budget(fn ->
               ComparisonLayerValidator.visible?(cycle, layers, expression)
             end)

    indirect = put_in(doc, [:objects, {3, 0}, :value], @ref)
    Limits.install(%{original | max_depth: 1})

    assert {:error, {:resource_limit_exceeded, _}} =
             PdfValidator.with_reader_budget(fn ->
               ComparisonLayerValidator.visible?(indirect, layers, @array)
             end)

    nested = put_in(doc, [:objects, {3, 0}, :value], [{:name, "Not"}, @ref])
    repeated = Map.put(@membership, "VE", [{:name, "And"}, @array, @array])
    Limits.install(%{original | max_entries: 4})

    assert {:error, {:resource_limit_exceeded, _}} =
             PdfValidator.with_reader_budget(fn ->
               ComparisonLayerValidator.visible?(nested, layers, repeated)
             end)

    refute PdfValidator.with_reader_budget(fn ->
             ComparisonLayerValidator.visible?(nested, layers, expression)
           end)
  end
end
