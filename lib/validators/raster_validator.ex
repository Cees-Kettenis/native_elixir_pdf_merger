defmodule NativeElixirPdfUtilities.Validators.RasterValidator do
  @moduledoc false
  alias NativeElixirPdfUtilities.{Diagnostics, Limits}
  alias NativeElixirPdfUtilities.Validators.{HtmlValidator, ResourceBudgetValidator}

  # Keep every canvas compatible with the native renderer's per-axis bound.
  @max_axis 32_768

  @doc "Returns the configured axis limit capped at the renderer's fixed maximum."
  @spec max_axis() :: pos_integer()
  def max_axis, do: min(Limits.get(:max_raster_dimension), @max_axis)

  @doc "Checks one canvas and charges the operation's pixels before any decoded RGBA allocation."
  @spec validate_dimensions(term(), term(), HtmlValidator.image_budget() | nil, String.t()) ::
          :ok | {:error, Diagnostics.detailed_error()}
  @spec validate_dimensions(
          term(),
          term(),
          HtmlValidator.image_budget() | nil,
          String.t(),
          atom()
        ) ::
          :ok | {:error, Diagnostics.detailed_error()}
  def validate_dimensions(width, height, budget, source, aggregate_stage \\ :limits) do
    with :ok <- if(is_nil(budget), do: :ok, else: HtmlValidator.validate_image_budget(budget)),
         :ok <- dimensions(width, height),
         :ok <- reserve_pixels(width * height, aggregate_stage),
         :ok <-
           if(is_nil(budget),
             do: :ok,
             else: HtmlValidator.reserve_decoded_image(budget, width, height, 4)
           ) do
      :ok
    else
      {:error, {reason, diagnostic}} ->
        {:error,
         {reason,
          Map.merge(diagnostic, %{source: source, message: source <> " " <> diagnostic.message})}}
    end
  end

  defp reserve_pixels(pixels, stage) do
    case ResourceBudgetValidator.reserve(:max_raster_pixels, pixels, stage) do
      :ok ->
        :ok

      {:error, {reason, diagnostic}} ->
        remaining = ResourceBudgetValidator.remaining(:max_raster_pixels)

        message =
          "would exceed cumulative max_raster_pixels (#{pixels} required, #{remaining} remaining)"

        {:error, {reason, %{diagnostic | message: message}}}
    end
  end

  defp dimensions(width, height) do
    max_dimension = Limits.get(:max_raster_dimension)
    max_pixels = Limits.get(:max_raster_pixels)

    cond do
      not (is_integer(width) and width > 0 and is_integer(height) and height > 0) ->
        Diagnostics.error(
          :style,
          :invalid_document,
          "raster dimensions must be positive integers"
        )

      width > max_dimension or height > max_dimension ->
        Diagnostics.error(
          :limits,
          :resource_limit_exceeded,
          "raster dimensions #{width}x#{height} exceed max_raster_dimension (#{max_dimension}-pixel per-axis limit)"
        )

      width * height > max_pixels ->
        Diagnostics.error(
          :limits,
          :resource_limit_exceeded,
          "raster dimensions #{width}x#{height} exceed max_raster_pixels (#{max_pixels}-pixel limit)"
        )

      width > 0x7FFFFFFF or height > 0x7FFFFFFF ->
        Diagnostics.error(
          :style,
          :invalid_document,
          "raster dimensions exceed the PNG signed 31-bit dimension range"
        )

      width > @max_axis or height > @max_axis ->
        Diagnostics.error(
          :limits,
          :resource_limit_exceeded,
          "raster dimensions #{width}x#{height} exceed the renderer's #{@max_axis}-pixel per-axis limit"
        )

      true ->
        :ok
    end
  end

  @doc "Checks the decoding working-buffer estimate before allocating raster pixels."
  @spec validate_working_buffers(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          String.t()
        ) ::
          :ok | {:error, Diagnostics.detailed_error()}
  def validate_working_buffers(inflated_bytes, output_bytes, largest_row, rows, source) do
    bytes = 3 * inflated_bytes + 3 * output_bytes + 64 * largest_row + 64 * rows
    maximum = Limits.get(:max_operation_memory_bytes)

    if bytes > maximum do
      Diagnostics.error(
        :limits,
        :resource_limit_exceeded,
        "#{source} decoding work buffers exceed max_operation_memory_bytes (#{maximum}-byte allowance)",
        source: source
      )
    else
      :ok
    end
  end
end
