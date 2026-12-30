defmodule NativeElixirPdfUtilities.Validators.PdfGraphicsValidator do
  @moduledoc false

  alias NativeElixirPdfUtilities.Diagnostics
  alias NativeElixirPdfUtilities.Pdf.Reader
  alias NativeElixirPdfUtilities.Validators.{PdfValidator, TextValidator}

  @colors %{"g" => 1, "G" => 1, "rg" => 3, "RG" => 3, "k" => 4, "K" => 4}
  @spaces %{"DeviceGray" => 1, "DeviceRGB" => 3, "DeviceCMYK" => 4}
  @line_keys %{"LW" => "w", "LC" => "J", "LJ" => "j", "ML" => "M"}
  @state_keys Map.keys(@line_keys) ++ ~w(Type D CA ca)

  @doc "Retains resource signatures for effects not captured in the painted appearance."
  @spec unmodeled_resources(map()) :: map()
  def unmodeled_resources(resources) do
    Enum.reduce(["ExtGState", "ColorSpace"], resources, fn key, result ->
      case result[key] do
        entries when is_map(entries) ->
          PdfValidator.charge_reader_budget(:max_work, map_size(entries))
          retained = Map.reject(entries, &modeled?(key, &1))

          if retained == %{},
            do: Map.delete(result, key),
            else: Map.put(result, key, retained)

        _ ->
          result
      end
    end)
  end

  defp modeled?(key, entry) do
    case {key, entry} do
      {"ExtGState", {_, state}} when is_map(state) ->
        Map.keys(state) -- @state_keys == []

      {"ColorSpace", {name, {:name, space}}} ->
        name not in ~w(DefaultGray DefaultRGB DefaultCMYK) and is_map_key(@spaces, space)

      _ ->
        false
    end
  end

  @doc false
  @spec numbers(map(), non_neg_integer(), pos_integer()) ::
          {:ok, [float()]} | {:error, Diagnostics.detailed_error()}
  def numbers(instruction, size, page) do
    case TextValidator.numbers(instruction.operands, size) do
      :error -> invalid(page, "#{instruction.operator} requires #{size} numeric operands")
      result -> result
    end
  end

  @doc "Clamps device color components to the unit interval before painting or comparing."
  @spec clamp_color([number()]) :: [number()]
  def clamp_color(values), do: Enum.map(values, &min(max(&1, 0.0), 1.0))

  @doc "Selects a PDF device color space or sets its current color for fill or stroke."
  @spec color(map(), map(), map()) :: {:ok, tuple()} | {:error, Diagnostics.detailed_error()}
  def color(%{operator: op, operands: args} = instruction, graphics, context) do
    fill? = op in ~w(g rg k cs sc scn)

    if op in ["cs", "CS"] do
      with [{:name, name}] <- args,
           {:ok, count} <- components(context, name) do
        # Selecting a space resets its color to black (ISO 32000-1 §8.6.5).
        initial = if count == 4, do: [0.0, 0.0, 0.0, 1.0], else: [0.0, 0.0, 0.0]
        {:ok, {:color, fill?, count, initial}}
      else
        {:error, _} = error -> error
        _ -> invalid(context.page, "#{op} requires a color space name")
      end
    else
      space = if fill?, do: graphics.fill_components, else: graphics.stroke_components
      count = Map.get(@colors, op, space)

      with {:ok, values} <- numbers(instruction, count, context.page) do
        {:ok, {:color, fill?, count, values}}
      end
    end
  end

  @doc false
  @spec components(map(), binary()) ::
          {:ok, pos_integer()} | {:error, Diagnostics.detailed_error()}
  def components(context, name) do
    cond do
      Map.has_key?(@spaces, name) ->
        {:ok, @spaces[name]}

      name == "Pattern" ->
        unsupported(context.page, "pattern color spaces")

      true ->
        doc = context.document

        with {:ok, spaces} <- Reader.fetch(doc, context.resources, "ColorSpace"),
             {:ok, value} <- Reader.fetch(doc, spaces, name),
             {:ok, resolved} <- Reader.resolve(doc, value) do
          case resolved do
            {:name, key} when is_map_key(@spaces, key) -> {:ok, @spaces[key]}
            _ -> unsupported(context.page, "color space /#{name}")
          end
        end
    end
  end

  @doc "Validates a line operator using the same rules as its ExtGState entry."
  @spec line(map(), pos_integer()) :: {:ok, tuple()} | {:error, Diagnostics.detailed_error()}
  def line(instruction, page) do
    case {instruction.operator, instruction.operands} do
      {"d", [{:array, pattern}, phase]} ->
        with {:ok, lengths} <- TextValidator.numbers(pattern, length(pattern)),
             {:ok, offset} <- TextValidator.number(phase) do
          dash(lengths, offset, page)
        else
          :error -> invalid(page, "dash lengths and phase must be numbers")
        end

      {"d", _} ->
        invalid(page, "d requires a dash array and phase")

      {op, _} ->
        with {:ok, [value]} <- numbers(instruction, 1, page), do: scalar(op, value, page)
    end
  end

  @doc "Resolves graphics state parameters, preserving unsupported keys for the caller's policy."
  @spec extended(map(), map(), pos_integer()) ::
          {:ok, [tuple()]} | {:error, Diagnostics.detailed_error()}
  def extended(document, attributes, page) do
    PdfValidator.charge_reader_budget(:max_work, map_size(attributes))

    Enum.reduce_while(attributes, {:ok, []}, fn {key, source}, {:ok, params} ->
      with {:ok, value} when not is_nil(value) <- Reader.resolve(document, source),
           true <- not is_number(value) or PdfValidator.valid_number?(value),
           {:ok, parameter} <- parameter(document, key, value, page) do
        {:cont, {:ok, [parameter | params]}}
      else
        {:ok, nil} -> {:cont, {:ok, params}}
        false -> {:halt, invalid(page, "graphics state /#{key} exceeds max_numeric_magnitude")}
        error -> {:halt, error}
      end
    end)
  end

  defp parameter(document, key, value, page) do
    cond do
      key == "D" ->
        with [pattern, offset] <- value,
             {:ok, lengths} when is_list(lengths) <- Reader.resolve(document, pattern),
             {:ok, numbers} <-
               PdfValidator.number_array(document, lengths, length(lengths),
                 source: "page #{page}"
               ),
             {:ok, phase} <- Reader.resolve(document, offset) do
          dash(numbers, phase, page)
        else
          {:error, _} = error -> error
          _ -> invalid(page, "graphics state /D requires a dash array and phase")
        end

      is_map_key(@line_keys, key) ->
        scalar(@line_keys[key], value, page)

      key == "Type" and value != {:name, "ExtGState"} ->
        invalid(page, "graphics state /Type must be /ExtGState")

      key in ["ca", "CA"] ->
        if is_number(value) and value >= 0 and value <= 1,
          do: {:ok, {:opacity, if(key == "ca", do: :fill_opacity, else: :stroke_opacity), value}},
          else: invalid(page, "ExtGState opacity must be between zero and one")

      true ->
        {:ok, {key, value}}
    end
  end

  defp scalar(op, value, page) do
    if is_number(value) and
         ((op == "w" and value >= 0) or (op == "M" and value >= 1) or
            (op in ["J", "j"] and (value == 0 or value == 1 or value == 2))) do
      {:ok, {:line, op, value * 1.0}}
    else
      invalid(page, "invalid line parameter for #{op}")
    end
  end

  defp dash(lengths, phase, page) do
    PdfValidator.charge_reader_budget(:max_work, length(lengths))

    if PdfValidator.valid_number?(phase) and phase >= 0 and
         Enum.all?(lengths, &(PdfValidator.valid_number?(&1) and &1 >= 0)) and
         (lengths == [] or Enum.any?(lengths, &(&1 > 0))) do
      # An empty pattern paints a solid stroke regardless of phase.
      {:ok, {:line, "d", {lengths, if(lengths == [], do: 0.0, else: phase)}}}
    else
      invalid(
        page,
        "dash lengths and phase must be nonnegative and the pattern cannot be all zero"
      )
    end
  end

  defp invalid(page, message),
    do: Diagnostics.error(:content, :invalid_pdf_input, message, source: "page #{page}")

  defp unsupported(page, feature),
    do:
      Diagnostics.error(:content, :unsupported_pdf_feature, "cannot render #{feature}",
        source: "page #{page}"
      )
end
