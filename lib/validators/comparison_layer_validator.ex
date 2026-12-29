defmodule NativeElixirPdfUtilities.Validators.ComparisonLayerValidator do
  @moduledoc false

  alias NativeElixirPdfUtilities.Validators.{OptionalContentValidator, PdfValidator}

  # ISO 32000-1 §8.11. The importer normalizes BaseState and the ON/OFF
  # overrides. Compare identities within one document, never by layer name.
  @doc false
  @spec prepare(map()) :: map()
  def prepare(context) do
    document = context.document

    case read(OptionalContentValidator.prepare(context)) do
      nil ->
        %{}

      %{"OCGs" => groups, "D" => config} ->
        off = MapSet.new(config["OFF"] || [])
        intent = intents(document, config["Intent"])
        dynamic = view_rules(document, config["AS"] || [])

        Map.new(groups, fn ref ->
          group = resolve(document, ref)
          names = intents(document, group["Intent"])

          state =
            cond do
              not MapSet.member?(intent, "All") and MapSet.disjoint?(intent, names) -> :ignored
              MapSet.member?(dynamic, ref) -> :unknown
              true -> not MapSet.member?(off, ref)
            end

          {ref, state}
        end)
    end
  catch
    :unknown_layer -> %{}
  end

  defp intents(document, value) do
    names = List.wrap(resolve(document, value) || {:name, "View"})

    PdfValidator.charge_reader_budget(:max_entries, length(names))

    MapSet.new(names, fn entry ->
      case resolve(document, entry) do
        {:name, name} -> name
        _ -> throw(:unknown_layer)
      end
    end)
  end

  # View usage applications may depend on viewer state such as zoom or
  # language. Print and export events do not change the initial screen view.
  defp view_rules(document, rules) do
    Enum.reduce(rules, MapSet.new(), fn entry, affected ->
      rule = read(PdfValidator.dictionary(document, entry))

      case resolve(document, rule["Event"]) do
        {:name, "View"} ->
          case resolve(document, rule["OCGs"]) do
            nil ->
              affected

            refs when is_list(refs) ->
              PdfValidator.charge_reader_budget(:max_entries, length(refs))
              Enum.reduce(refs, affected, &MapSet.put(&2, &1))

            _ ->
              throw(:unknown_layer)
          end

        {:name, event} when event in ["Print", "Export"] ->
          affected

        _ ->
          throw(:unknown_layer)
      end
    end)
  end

  @doc false
  @spec visible?(map(), map(), term()) :: boolean() | :unknown
  def visible?(document, layers, member) do
    case Map.fetch(layers, member) do
      {:ok, :ignored} ->
        true

      {:ok, state} ->
        state

      :error ->
        membership = read(PdfValidator.dictionary(document, member))
        unless resolve(document, membership["Type"]) == {:name, "OCMD"}, do: throw(:unknown_layer)

        case membership["VE"] do
          nil -> policy(document, layers, membership)
          expression -> expression(document, layers, expression, 1)
        end
    end
  catch
    :unknown_layer -> :unknown
  end

  defp policy(document, layers, membership) do
    entry = membership["OCGs"]

    refs =
      case read(PdfValidator.resolve(document, entry, missing_reference: :null)) do
        nil -> []
        refs when is_list(refs) -> refs
        _ -> [entry]
      end

    PdfValidator.charge_reader_budget(:max_entries, length(refs))

    # Table 99 ignores null entries and references to deleted objects.
    states =
      Enum.reduce(refs, [], fn ref, states ->
        case Map.fetch(layers, ref) do
          {:ok, :ignored} ->
            states

          {:ok, state} when is_boolean(state) ->
            [state | states]

          _ ->
            value = read(PdfValidator.resolve(document, ref, missing_reference: :null))
            if is_nil(value), do: states, else: throw(:unknown_layer)
        end
      end)

    case {states, resolve(document, membership["P"])} do
      {[], _} -> true
      {_, policy} when policy in [nil, {:name, "AnyOn"}] -> Enum.any?(states)
      {_, {:name, "AllOn"}} -> Enum.all?(states)
      {_, {:name, "AnyOff"}} -> not Enum.all?(states)
      {_, {:name, "AllOff"}} -> not Enum.any?(states)
      _ -> throw(:unknown_layer)
    end
  end

  # Indirect arrays can form cycles or a small graph with many repeated
  # operands. Bound both depth and aggregate visits using the reader budget.
  defp expression(document, layers, entry, depth) do
    case PdfValidator.validate_value_depth(depth) do
      :ok -> :ok
      error -> PdfValidator.abort_reader_budget(error)
    end

    PdfValidator.charge_reader_budget(:max_entries, 1)

    case resolve(document, entry) do
      [operator | [_ | _] = values] ->
        operands = Enum.map(values, &expression(document, layers, &1, depth + 1))

        case {resolve(document, operator), operands} do
          {{:name, "Not"}, [one]} -> not one
          {{:name, "And"}, _} -> Enum.all?(operands)
          {{:name, "Or"}, _} -> Enum.any?(operands)
          _ -> throw(:unknown_layer)
        end

      _ when depth > 1 ->
        case Map.get(layers, entry) do
          state when is_boolean(state) -> state
          _ -> throw(:unknown_layer)
        end

      _ ->
        throw(:unknown_layer)
    end
  end

  defp resolve(document, entry), do: read(PdfValidator.resolve(document, entry))

  defp read(result) do
    case result do
      {:ok, value} -> value
      {:error, {:resource_limit_exceeded, _}} -> PdfValidator.abort_reader_budget(result)
      _ -> throw(:unknown_layer)
    end
  end
end
