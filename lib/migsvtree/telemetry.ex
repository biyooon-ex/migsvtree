defmodule MigSVtree.Telemetry do
  @moduledoc false
  # Emits `:telemetry` spans when the application has `:telemetry` in its deps
  # (it is an optional dependency of migsvtree). Without it, `span/3` only runs
  # the function. AtomVM applications leave `:telemetry` out: the telemetry
  # application is not started there, so every event would log a warning.
  #
  # Whether `:telemetry` is there is decided when migsvtree is compiled; an
  # optional dependency that the application has is compiled before migsvtree.

  @doc false
  @spec span([atom()], map(), (-> {result, map()})) :: result when result: term()
  if Code.ensure_loaded?(:telemetry) do
    def span(event, metadata, fun), do: :telemetry.span(event, metadata, fun)
  else
    def span(_event, _metadata, fun) do
      {result, _stop_metadata} = fun.()
      result
    end
  end
end
