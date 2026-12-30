defmodule NativeElixirPdfUtilities.Validators.PdfPageGeometryValidator do
  @moduledoc false

  alias NativeElixirPdfUtilities.Diagnostics
  alias NativeElixirPdfUtilities.Validators.PdfValidator

  @typep result(value) :: {:ok, value} | {:error, Diagnostics.detailed_error()}

  @doc "Resolves the inherited rotation, retaining an omitted entry for page rewrites."
  @spec rotation(map(), term()) :: result(integer() | nil) | :error
  def rotation(document, value) do
    with {:ok, degrees} <- PdfValidator.resolve(document, value) do
      if is_nil(degrees) or (is_integer(degrees) and rem(degrees, 90) == 0),
        do: {:ok, degrees},
        else: :error
    end
  end

  @doc "Returns the MediaBox and orientation in default user space for positioned text."
  @spec frame(map(), map(), pos_integer()) :: result(map())
  def frame(document, page, number) do
    with {:ok, media} <- rectangle(document, page.media_box, "MediaBox", number) do
      case rotation(document, page.rotate) do
        {:ok, rotate} ->
          {:ok, %{media_box: media, rotate: rotate, rotation: Integer.mod(rotate || 0, 360)}}

        failure ->
          invalid(number, "has a malformed effective Rotate", failure)
      end
    end
  end

  @doc "Measures a physical page. Visible geometry also retains the unclipped CropBox for assembly."
  @spec prepare(map(), map(), pos_integer(), :media | :visible) :: result(map())
  def prepare(document, page, number, scope) do
    with {:ok, frame} <- frame(document, page, number),
         {:ok, unit} <- user_unit(document, page.dictionary, number),
         {:ok, {width, height}} <- dimensions(frame.media_box, unit, frame.rotation, number) do
      geometry =
        Map.merge(frame, %{
          user_unit: unit,
          width: width,
          height: height,
          crop_box: nil,
          visible_box: frame.media_box
        })

      if scope == :visible and not is_nil(page.crop_box) do
        [left, bottom, right, top] = frame.media_box

        with {:ok, [l, b, r, t] = crop} <- rectangle(document, page.crop_box, "CropBox", number),
             box = [max(left, l), max(bottom, b), min(right, r), min(top, t)],
             {:ok, {width, height}} <- dimensions(box, unit, frame.rotation, number) do
          {:ok, %{geometry | crop_box: crop, visible_box: box, width: width, height: height}}
        end
      else
        {:ok, geometry}
      end
    end
  end

  @doc "Prepares content, resources and the visible coordinate transforms for painting and comparison."
  @spec normalized_page(map(), map(), pos_integer()) :: result(map())
  def normalized_page(document, page, page_number) do
    with {:ok, geometry} <-
           prepare(document, page, page_number, :visible),
         {:ok, resources} <- resolved_resources(document, page.resources),
         {:ok, contents} <- PdfValidator.content_references(document, page.dictionary) do
      %{visible_box: crop_box, rotation: rotation, user_unit: unit} = geometry
      normalization = normalization_matrix(crop_box, rotation, unit)
      inverse = inverse_normalization_matrix(crop_box, rotation, unit)

      with :ok <-
             PdfValidator.validate_geometry_numbers(
               [geometry.width, geometry.height] ++ normalization ++ inverse
             ) do
        {:ok,
         %{
           page_number: page_number,
           ref: page.ref,
           dictionary: page.dictionary,
           resources: resources,
           contents: contents,
           media_box: geometry.media_box,
           crop_box: crop_box,
           rotation: rotation,
           user_unit: unit,
           width: geometry.width,
           height: geometry.height,
           normalization: normalization,
           inverse_normalization: inverse
         }}
      else
        {:error, {reason, diagnostic}} ->
          page_error(page_number, "has invalid page geometry: #{diagnostic.message}", reason)
      end
    else
      {:error, {:resource_limit_exceeded, diagnostic}} ->
        {:error,
         {:resource_limit_exceeded,
          Diagnostics.with_context(diagnostic, source: "page #{page_number}")}}

      {:error, {:invalid_pdf_input, %{stage: :page_tree}}} = error ->
        error

      _error ->
        page_error(page_number, "has malformed page geometry or resources")
    end
  rescue
    ArithmeticError -> page_error(page_number, "has unrepresentable page geometry")
  end

  defp resolved_resources(document, value) do
    with {:ok, resolved} <- PdfValidator.resolve(document, value) do
      case resolved do
        nil ->
          {:ok, %{}}

        resources when is_map(resources) ->
          with {:ok, resources} <- materialize_resource_category(document, resources, "XObject") do
            materialize_resource_category(document, resources, "ExtGState")
          end

        _ ->
          :error
      end
    end
  end

  defp materialize_resource_category(document, resources, category) do
    case Map.get(resources, category) do
      nil ->
        {:ok, resources}

      value ->
        with {:ok, dictionary} <- PdfValidator.dictionary(document, value) do
          {:ok, Map.put(resources, category, dictionary)}
        end
    end
  end

  defp normalization_matrix([left, bottom, right, top], rotation, user_unit) do
    case rotation do
      0 -> [user_unit, 0.0, 0.0, user_unit, -left * user_unit, -bottom * user_unit]
      90 -> [0.0, -user_unit, user_unit, 0.0, -bottom * user_unit, right * user_unit]
      180 -> [-user_unit, 0.0, 0.0, -user_unit, right * user_unit, top * user_unit]
      270 -> [0.0, user_unit, -user_unit, 0.0, top * user_unit, -left * user_unit]
    end
  end

  # Invert this scaled right-angle transform directly. Squaring UserUnit in a
  # determinant can overflow or underflow while its reciprocal is representable.
  defp inverse_normalization_matrix([left, bottom, right, top], rotation, user_unit) do
    inverse = 1 / user_unit

    case rotation do
      0 -> [inverse, 0.0, 0.0, inverse, left, bottom]
      90 -> [0.0, inverse, -inverse, 0.0, right, bottom]
      180 -> [-inverse, 0.0, 0.0, -inverse, right, top]
      270 -> [0.0, -inverse, inverse, 0.0, left, top]
    end
  end

  defp page_error(page_number, message, reason \\ :invalid_pdf_input) do
    Diagnostics.error(:geometry, reason, "page #{page_number} #{message}",
      source: "page #{page_number}"
    )
  end

  defp rectangle(document, value, name, number) do
    case PdfValidator.number_array(document, value, 4) do
      {:ok, [x1, y1, x2, y2]} when x1 == x2 or y1 == y2 ->
        invalid(number, "has a zero-area effective #{name}")

      {:ok, [x1, y1, x2, y2] = box} ->
        # Either diagonal may be given in either order (ISO 32000-1 §7.9.5).
        if Enum.all?(box, &match?({:ok, _}, PdfValidator.float_number(&1))),
          do: {:ok, [min(x1, x2), min(y1, y2), max(x1, x2), max(y1, y2)]},
          else: invalid(number, "has unrepresentable #{name} geometry")

      _ when is_nil(value) ->
        invalid(number, "is missing an effective #{name}")

      failure ->
        invalid(number, "has a malformed effective #{name}", failure)
    end
  end

  defp user_unit(document, dictionary, number) do
    case PdfValidator.optional_entry(document, dictionary, "UserUnit", 1) do
      {:ok, unit} when is_number(unit) and unit > 0 ->
        case PdfValidator.float_number(unit) do
          {:ok, value} ->
            {:ok, value}

          :error ->
            invalid(
              number,
              "has a UserUnit outside the representable max_numeric_magnitude range"
            )
        end

      failure ->
        invalid(number, "has a UserUnit value that is not a positive number", failure)
    end
  end

  defp dimensions([left, bottom, right, top], unit, rotation, number) do
    # Subtract before converting to points so nearby large integer coordinates stay distinct.
    width = (right - left) * unit
    height = (top - bottom) * unit

    cond do
      left >= right or bottom >= top ->
        invalid(
          number,
          "has an invalid effective page box because CropBox and MediaBox do not overlap in area"
        )

      width <= 0 or height <= 0 or not PdfValidator.valid_number?(width) or
          not PdfValidator.valid_number?(height) ->
        invalid(number, "has unrepresentable physical page geometry within max_numeric_magnitude")

      rotation in [90, 270] ->
        {:ok, {height, width}}

      true ->
        {:ok, {width, height}}
    end
  rescue
    ArithmeticError -> invalid(number, "has unrepresentable physical page geometry")
  end

  defp invalid(number, message, failure \\ nil) do
    source = "page #{number}"

    case failure do
      {:error, {:resource_limit_exceeded, diagnostic}} ->
        {:error, {:resource_limit_exceeded, Diagnostics.with_context(diagnostic, source: source)}}

      _ ->
        Diagnostics.error(:page_tree, :invalid_pdf_input, "#{source} #{message}", source: source)
    end
  end
end
