defmodule BeamLisp.CheckPrototype do
  @definition_heads ~w(def defn defn- defmacro defmulti defprotocol defrecord deftype)
  @excluded_dirs ~w(_build deps research)

  def main(args) do
    paths = args |> targets() |> Enum.flat_map(&collect_target/1) |> Enum.uniq() |> Enum.sort()
    if paths == [], do: raise(ArgumentError, "no source files found")

    extensions = BeamLisp.Tiers.source_extensions()
    paths = Enum.filter(paths, &source?(&1, extensions))
    if paths == [], do: raise(ArgumentError, "no source files found")

    {errors, advisories} =
      paths
      |> Task.async_stream(&check/1, max_concurrency: System.schedulers_online(), timeout: :infinity)
      |> Enum.reduce({0, 0}, &report/2)

    IO.puts("Checked #{length(paths)} sources · #{errors} errors · #{advisories} advisories")
    if errors > 0, do: 1, else: 0
  rescue
    error ->
      IO.puts(:stderr, "bl-check: #{Exception.message(error)}")
      2
  end

  defp targets([]), do: ["."]
  defp targets(paths), do: paths

  defp source?(path, extensions), do: String.ends_with?(path, extensions)

  defp collect_target(path) do
    path = Path.expand(path)

    case File.stat!(path).type do
      :regular -> [path]
      :directory -> Enum.reverse(collect_tree(path, []))
      _ -> raise ArgumentError, "expected a regular file or directory: #{path}"
    end
  end

  defp collect_tree(dir, files) do
    Enum.reduce(File.ls!(dir), files, fn name, acc ->
      if String.starts_with?(name, ".") or name in @excluded_dirs or
           (name == "fixtures" and Path.basename(dir) == "test") do
        acc
      else
        path = Path.join(dir, name)

        case File.lstat!(path).type do
          :directory -> collect_tree(path, acc)
          :regular -> [path | acc]
          :symlink -> if File.regular?(path), do: [path | acc], else: acc
          _ -> acc
        end
      end
    end)
  end

  defp check(path) do
    source = BeamLisp.Loader.read_source(path)

    case BeamLisp.Ns.Reader.read(source, %{file: path, diagnostics: :collect}) do
      %{ok: forms} -> {:ok, path, repeats(forms)}
      %{error: %{msg: msg} = diag} -> {:error, path, diag[:line], diag[:col], msg}
    end
  rescue
    error -> {:error, path, nil, nil, Exception.message(error)}
  end

  defp repeats(forms) do
    {_, repeated} =
      Enum.reduce(forms, {MapSet.new(), []}, fn form, {seen, repeated} = acc ->
        case definition(form) do
          {name, line} ->
            if MapSet.member?(seen, name) do
              {seen, [{name, line} | repeated]}
            else
              {MapSet.put(seen, name), repeated}
            end

          nil ->
            acc
        end
      end)

    Enum.reverse(repeated)
  end

  defp definition(form) do
    bare = apply(:"Elixir.BeamLisp.Ns.Reader-node", :"node-form", [form])

    case bare do
      {:list, [{:symbol, head}, binding | _]} when head in @definition_heads ->
        case apply(:"Elixir.BeamLisp.Ns.Reader-node", :"node-form", [binding]) do
          {:symbol, name} ->
            pos = apply(:"Elixir.BeamLisp.Ns.Reader-node", :"node-pos", [form])
            {name, if(pos, do: pos[:line])}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp report({:ok, {:ok, path, repeated}}, {errors, advisories}) do
    Enum.each(repeated, fn {name, line} ->
      IO.puts(:stderr, "#{location(path, line, nil)}: repeated definition #{name}")
    end)

    {errors, advisories + length(repeated)}
  end

  defp report({:ok, {:error, path, line, col, message}}, {errors, advisories}) do
    IO.puts(:stderr, "#{location(path, line, col)}: #{message}")
    {errors + 1, advisories}
  end

  defp report({:exit, reason}, {errors, advisories}) do
    IO.puts(:stderr, "reader worker failed: #{inspect(reason)}")
    {errors + 1, advisories}
  end

  defp location(path, line, col) do
    [Path.relative_to_cwd(path), line, col] |> Enum.reject(&is_nil/1) |> Enum.join(":")
  end
end

System.halt(BeamLisp.CheckPrototype.main(System.argv()))
