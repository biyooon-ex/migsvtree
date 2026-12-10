# Tests tagged :zenoh need a zenohd. It is started here (see
# MigSVtree.Test.Zenohd) and stops with this BEAM. Without zenohd installed,
# those tests are skipped.
case MigSVtree.Test.Zenohd.start() do
  :ok ->
    ExUnit.start()

  {:error, reason} ->
    IO.puts("zenohd not available (#{inspect(reason)}); skipping tests tagged :zenoh")
    ExUnit.start(exclude: [:zenoh])
end
