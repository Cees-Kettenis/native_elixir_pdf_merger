defmodule NativeElixirPdfUtilities.Validators.CollectionValidator do
  @moduledoc false

  @doc "Admits unique keyword options, bounding all scans by the supported key count."
  @spec options(term(), [atom()]) ::
          {:ok, map()} | {:unknown, [atom()]} | :invalid_keys | :invalid
  def options(values, allowed) do
    with {:ok, count} <- bounded_length(values, length(allowed)),
         true <- Keyword.keyword?(values) do
      options = Map.new(values)

      case Map.keys(options) -- allowed do
        [] when map_size(options) == count -> {:ok, options}
        [] -> :invalid_keys
        unknown -> {:unknown, Enum.sort(unknown)}
      end
    else
      :limit_exceeded -> :invalid_keys
      _ -> :invalid
    end
  end

  @doc "Checks list structure when the caller has no length ceiling. Use bounded_length/2 for limited inputs."
  @spec proper_list?(term()) :: boolean()
  def proper_list?(values) do
    # In a guard, length/1 fails the match for an improper tail.
    case values do
      list when is_list(list) and length(list) >= 0 -> true
      _ -> false
    end
  end

  @doc "Counts a proper list up to its owning validator's configured ceiling, without enumeration or copying."
  @spec bounded_length(term(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | :invalid | :limit_exceeded
  def bounded_length(values, maximum) do
    count(values, maximum, 0)
  end

  defp count(values, maximum, length) do
    case values do
      [] -> {:ok, length}
      [_value | rest] when length < maximum -> count(rest, maximum, length + 1)
      [_value | _rest] -> :limit_exceeded
      _ -> :invalid
    end
  end
end
