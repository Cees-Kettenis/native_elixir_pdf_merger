defmodule NativeElixirPdfUtilities.Validators.RenderGraphicsValidator do
  @moduledoc false

  alias NativeElixirPdfUtilities.Diagnostics
  alias NativeElixirPdfUtilities.Pdf.Reader

  alias NativeElixirPdfUtilities.Validators.{
    PdfGraphicsValidator,
    PdfValidator,
    TextValidator
  }

  @segments %{"m" => 2, "l" => 2, "c" => 6, "v" => 4, "y" => 4, "re" => 4, "h" => 0}
  @paint ~w(S s f F f* B B* b b* n)
  @modes ~w(Normal Multiply Screen Overlay Darken Lighten ColorDodge ColorBurn HardLight SoftLight Difference Exclusion Hue Saturation Color Luminosity)

  @doc false
  @spec prepare(map(), map(), map(), map()) ::
          {:ok, tuple()} | {:error, Diagnostics.detailed_error()}
  def prepare(%{operator: op, operands: args} = instruction, graphics, path, context) do
    page = context.page

    cond do
      op in @paint and args == [] ->
        {:ok, {:paint, op}}

      op in @paint or path.clip != nil ->
        invalid(page, "expected a path ending operator without operands")

      op in ["W", "W*"] and args == [] ->
        {:ok, {:clip, if(op == "W*", do: "evenodd", else: "nonzero")}}

      is_map_key(@segments, op) ->
        if path.current == nil and op not in ["m", "re"] do
          invalid(page, "#{op} requires a current point")
        else
          with {:ok, points} <-
                 PdfGraphicsValidator.numbers(instruction, @segments[op], page) do
            {:ok, {:segment, op, points}}
          end
        end

      op == "cm" and path.current == nil ->
        with {:ok, matrix} <- TextValidator.compose_matrix(args, graphics.matrix, page, op),
             :ok <- PdfValidator.validate_geometry_numbers(matrix) do
          {:ok, {:state, %{graphics | matrix: matrix}}}
        end

      op in ~w(g G rg RG k K cs CS sc SC scn SCN) ->
        PdfGraphicsValidator.color(instruction, graphics, context)

      true ->
        with {:ok, state} <- state(instruction, graphics, context) do
          {:ok, {:state, state}}
        end
    end
  end

  defp state(%{operator: op, operands: args} = instruction, graphics, context) do
    page = context.page

    case {op, args} do
      {"gs", [{:name, name}]} ->
        doc = context.document

        with {:ok, reference} <- Reader.fetch(doc, context.resources["ExtGState"], name),
             {:ok, attributes} <- Reader.dictionary(doc, reference),
             {:ok, parameters} <- PdfGraphicsValidator.extended(doc, attributes, page) do
          Enum.reduce_while(parameters, {:ok, graphics}, fn param, {:ok, state} ->
            case parameter(param, state, page) do
              {:ok, updated} -> {:cont, {:ok, updated}}
              error -> {:halt, error}
            end
          end)
        end

      {op, _} when op in ~w(w J j M d) ->
        with {:ok, param} <- PdfGraphicsValidator.line(instruction, page) do
          parameter(param, graphics, page)
        end

      {"i", _} ->
        with {:ok, [value]} <- PdfGraphicsValidator.numbers(instruction, 1, page) do
          parameter({"FL", value}, graphics, page)
        end

      {"ri", [{:name, _}]} ->
        {:ok, graphics}

      {op, _} when op in ~w(W W* ri cm) ->
        invalid(page, "invalid operands or path state for #{op}")

      _ ->
        unsupported(page, "graphics operator #{op}")
    end
  end

  defp parameter(param, state, page) do
    case param do
      {:line, "w", width} ->
        {:ok, %{state | width: width}}

      {:line, "J", cap} ->
        {:ok, %{state | cap: elem({"butt", "round", "square"}, trunc(cap))}}

      {:line, "j", join} ->
        {:ok, %{state | join: elem({"miter", "round", "bevel"}, trunc(join))}}

      {:line, "M", miter} ->
        {:ok, %{state | miter: miter}}

      {:line, "d", dash} ->
        {:ok, %{state | dash: dash}}

      {:opacity, property, alpha} ->
        {:ok, Map.put(state, property, alpha)}

      {"BM", {:name, mode}} when mode in @modes ->
        {:ok, %{state | blend: mode |> Macro.underscore() |> String.replace("_", "-")}}

      {"Type", {:name, "ExtGState"}} ->
        {:ok, state}

      {"RI", {:name, _}} ->
        {:ok, state}

      {"FL", flatness} when is_number(flatness) and flatness >= 0 and flatness <= 100 ->
        {:ok, state}

      {"SA", adjust} when is_boolean(adjust) ->
        {:ok, state}

      {"SMask", {:name, "None"}} ->
        {:ok, state}

      {key, false} when key in ~w(AIS OP op) ->
        {:ok, state}

      {"OPM", mode} when mode in [0, 1] ->
        {:ok, state}

      {"TK", true} ->
        {:ok, state}

      {key, _} when key in ~w(FL SA RI) ->
        invalid(page, "invalid graphics state value for /#{key}")

      {key, _} ->
        unsupported(page, "graphics state parameter /#{key}")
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
