defmodule Purserl do
  use GenServer
  alias IO.ANSI, as: Color

  # """
  # x = {"2023-05-15T13:12:07.843447Z", "handle_info", "{\"warnings .... # i.e. whole log handle_info line
  # {_, _, inp} = x
  # Process.send(:purserl_compiler, {42, {:data, {:eol, inp}}}, [])
  # """

  ###

  @build_cache_version 2

  def start(config) do
    case GenServer.start(__MODULE__, config, name: __MODULE__) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      res -> res
    end
  end

  def env_variables() do
    [{~c"PURS_LOOP_EVERY_SECOND", ~c"1"}, {~c"PURS_FORCE_COLOR", ~c"1"}]
  end

  @impl true
  def init(config) do
    # 1. run spago to get at the `purs` cmd it builds
    # 2. terminate spago as soon as it prints its `purs` cmd
    # 3. run that `purs` cmd ourselves
    # 4. init is done
    # 5. repeat step 3 forever, on `recompile`

    # IO.inspect({:init_purserl, config})

    state = %{
      port: nil,
      caller: {[], []},
      compile_times: %{},
      purs_files: config |> Keyword.get(:purs_files, nil),
      purs_cmd: config |> Keyword.get(:purs_cmd, nil),
      extract_cmd: config |> Keyword.get(:purs_cmd, "") == "",
      purs_args: config |> Keyword.get(:purs_args, ""),
      ctx_lines_above: config |> Keyword.get(:ctx_lines_above, 3),
      ctx_lines_below: config |> Keyword.get(:ctx_lines_below, 3),
      logfile:
        case config |> Keyword.get(:logfile_path, nil) do
          nil ->
            nil

          path ->
            dirpath =
              path
              |> String.reverse()
              |> String.split("/", parts: 2)
              |> Enum.reverse()
              |> List.first("")
              |> String.reverse()

            with :ok <- File.mkdir_p(dirpath),
                 {:ok, file} <- File.open(path, [:utf8, :append]) do
              file
            else
              err ->
                runtime_bug(
                  nil,
                  {"purerlex: failed to create folders or open file, disabling debug logging",
                   {:logfile_path, path}, {:err, err}}
                )

                nil
            end
        end,
      build_error_cache_path: config |> Keyword.get(:build_error_cache, nil),
      build_cache_path: config |> Keyword.get(:build_cache, nil),
      build_cache: nil,
      available_modules: %{},
      tasks: [],
      erl_error_count: 0,
      erl_failed_modules: [],
      module_positions: %{},
      erl_steps: %{},
      started_at: nil,
      previous_errors: [],
      is_compiling: false,
    }

    log("init", {config, System.get_env()}, state.logfile)

    # NOTE[drathier]: don't attempt this shit anymore. Just put in `erlc_paths: ["output"]` and live with it. It's incredibly hard to speed things up further. Whenever it starts recompiling 30+ files for no reason, nuke the entire _build folder and do a clean build.
    # IO.inspect({:pre_mix_erlang})
    # res = Mix.Tasks.Compile.Erlang.run([erlc_paths: ["output"]])
    # IO.inspect({:done_mix_erlang, res})

    # compile all erl files, so we can recover from aborted builds and so that this runs in CI
    # files = Mix.Utils.extract_files(["output"], [:erl])
    # IO.inspect({:start_prebuild_erlc, files})
    # files |> Enum.map(fn x -> compile_erlang(x) end)
    # IO.inspect({:done_prebuild_erlc, files})

    state = if state.purs_cmd == nil do
      start_spago(state)
    else
      run_purs(state)
    end

    {:ok, state}
  end

  def compile_times() do
    GenServer.call(__MODULE__, :compile_times)
  end

  def durations() do
    compile_times()
    |> Enum.map(fn {module, %{start: s, end: e}} -> {module, DateTime.diff(e, s, :millisecond)} end)
    |> Enum.into(%{})
  end

  def durations_dump() do
    File.write("durations.json", durations() |> Jason.encode!())
  end

  def start_spago(state) do
    # NOTE[fh]: cmd has to be charlist strings (~c"qwe"), not binary strings ("qwe")
    # NOTE[em]: I used regular strings without problems, not sure if this comment is factual
    cmd = ~c"spago build --purs-args \"--codegen erl\" -v --no-psa"

    port =
      port_open(
        {:spawn, cmd},
        [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:env, [{~c"PURS_LOOP_EVERY_SECOND", ~c"0"}]},
          {:line, 999_999_999}
        ],
        state
      )

    %{state | port: port}
  end

  def run_purs(state) do
    port =
      port_open(
        {:spawn, state.purs_cmd <> " " <> state.purs_args},
        [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:env, env_variables()},
          {:line, 999_999_999}
        ],
        state
      )
    %{state | port: port}
  end

  # logging wrappers
  def port_open(arg, opts, state) do
    log("port_open", {arg, opts}, state.logfile)
    Port.open(arg, opts)
  end

  def port_command(port, msg, opts, state) do
    log("port_command", {port, msg, opts}, state.logfile)
    Port.command(port, msg, opts)
  end

  def port_close(port, state) do
    log("port_close", {port}, state.logfile)
    Port.close(port)
  end

  def log(tag, msg, logfile) do
    case logfile do
      nil ->
        nil

      f ->
        contents = {self(), DateTime.utc_now() |> DateTime.to_iso8601(), tag, msg}

        contents_str =
          inspect(contents, width: :infinity, printable_limit: :infinity, limit: :infinity)

        IO.puts(f, contents_str)
    end

    nil
  end

  def print_pretty_status(state, module) do
    # NOTE[em]: Sometimes we get errors before a module has started to compile
    case state.module_positions[module] do
      {_, _, _} = args -> print_pretty_status(state, args, module)
      nil -> nil
    end
  end
  def print_pretty_status(state, {pos, step_in_brackets, s_version}, module) do
    rows = :maps.size(state.module_positions)
    {new_line, color, label} =
      case state.erl_steps[module] do
        nil ->
          {true, :yellow, "Purs"}
        :error ->
          {false, :red, "Err "}
        0 ->
          {false, :yellow, "Erl "}
        n when is_integer(n) ->
          {false, :green, String.duplicate("*", min(n, 4)) <> String.duplicate(" ", 4 - min(n, 4))}
      end
    offset = rows - pos
    move_up =
      case new_line do
        true -> ""
        false -> String.duplicate(Color.cursor_up(), offset)
      end
    move_down =
      case new_line do
        true -> ""
        false ->
          # NOTE[em]: There used to be a `cursor_down` here instead of a "\n",
          # but for some reason the behavior of the shell changed in OTP 28 and
          # broke the verbose output. \n works well in OTP 27 as well.
          String.duplicate("\n", offset - 1)
      end
    clear =
      case new_line do
        true -> ""
        false -> Color.clear_line()
      end

    verbose = not Enum.member?(["", "0", "false"], System.get_env("PURERLEX_VERBOSE", ""))

    max_length =
        case :io.columns() do
          {:ok, cols} -> cols
          {:error, :enotsup} -> 10000
        end

    # NOTE[em]: It is a bit complex to calculate what should be output since
    # the IO device may shrink and we also need to color some parts. Colors
    # don't take up IO device width.
    output_row =
      [step_in_brackets, " ", s_version, " ", label, " ", module]
      |> Enum.reduce({max_length, []}, fn s, {remaining, acc} ->
        sliced = String.slice(s, 0, remaining)
        out =
          case s do
            ^label -> Color.format([color, sliced])
            _ -> sliced
          end
        {remaining - String.length(sliced), [out | acc]}
      end)
      |> elem(1)
      |> Enum.reverse()

    # [ 0 of 0 ] SXX Purs Module.Mod
    case :io.rows() do
      # NOTE[em]: When not verbose we should only overwrite a single line with a new modules each time
      {:ok, _} when not verbose and new_line ->
        IO.write([Color.cursor_up(), Color.clear_line(), output_row, "\n"])

      # NOTE[em]: Verbose prints every module on a new line and updates the line continuously
      {:ok, n} when verbose and n > offset ->
        IO.write([move_up, clear, output_row, "\n", move_down])

      # NOTE[em]: No terminal means we write new modules on their own line
      {:error, :enotsup} when new_line ->
        IO.write([output_row, "\n"])

      # NOTE[em]: It is possible to end up here if a row outside the screen needed to be updated
      _ ->
        nil
    end
  end

  @impl true
  def handle_info({_port, {:data, {:eol, msg}}}, state) do
    # log whenever we get something, if applicable
    log("handle_info", msg, state.logfile)

    cond do
      # spago
      msg |> String.contains?("Running command: `purs compile") and state.extract_cmd ->
        port_close(state.port, state)

        {:ok, cmd} = extract_purs_cmd(msg)
        state = run_purs(%{state | purs_cmd: cmd})
        {:noreply, state}

      state.purs_cmd == nil ->
        {:noreply, state}

      # purs
      msg |> String.starts_with?("###") ->
        cond do
          msg == "### launching compiler" ->
            # NOTE[em]: We don't reset compile times here in order to update
            # them incrementally with new recompiles
            {:noreply, %{ state | module_positions: %{},
                                  erl_steps: %{} }}

          msg == "### read externs" ->
            {:noreply, state}

          msg |> String.starts_with?("### done compiler: 0") ->
            state = await_tasks(state)
            GenServer.cast(__MODULE__, {:finish_up, :ok})
            {:noreply, state}

          msg |> String.starts_with?("### done compiler: 1") ->
            state = await_tasks(state)
            GenServer.cast(__MODULE__, {:finish_up, :err})
            {:noreply, state}

          msg |> String.starts_with?("### erl-same:") ->

            "### erl-same:" <> path_to_changed_file = msg
            module_name =
              case path_to_changed_file |> String.split("/") do
                ["output", module | _ ] ->
                  if path_to_changed_file |> String.ends_with?(".erl") do
                    GenServer.cast(__MODULE__, {:erl_step_complete, module})
                  end
                  module
                _ ->
                  nil
              end

            {:noreply, state |> complete_purs_module(module_name)}

          msg |> String.starts_with?("### erl-diff:") ->

            "### erl-diff:" <> path_to_changed_file = msg

            module_name =
              case path_to_changed_file |> String.split("/") do
                ["output", module | _ ] ->
                  module
                _ ->
                  nil
              end

            # calling erlang compiler on files as we go; purs will continue running in its own thread and we'll read its next output when we're done compiling this file. This hopefully and apparently speeds up erlang compilation.
            state = cond do
              path_to_changed_file |> String.ends_with?(".erl") ->
                pid = :erlang.spawn_link(__MODULE__, :compile_erlang, [path_to_changed_file, module_name, state.logfile])
                %{ state | tasks: [pid|state.tasks] }

              true ->
                state
            end

            {:noreply, state |> complete_purs_module(module_name)}

          true ->
            {:noreply, state}
        end

      true ->
        # is it json errors?
        case Jason.decode(msg) do
          {:ok, v} ->
            # yes, now do stuff with it
            process_warnings(state, v["warnings"], v["errors"], :wip)

            v["errors"]
            |> Enum.map(fn %{"moduleName" => mod} -> GenServer.cast(__MODULE__, {:got_error, mod}) end)

            {:noreply, state}

          {:error, _} ->
            # nope, is it a "[123 of 456] Compiling ..." line?
            cond do
              msg |> String.contains?(" Compiling ") ->
                # [ 848 of 1058] Compiling S64 Lesslie.Fortnox.Streams.Storage
                [step_in_brackets, v_and_mod] = msg |> String.split(" Compiling ", parts: 2)
                [s_version, module|_] = v_and_mod |> String.split(" ")

                module_info = {:maps.size(state.module_positions), step_in_brackets, s_version}
                state = %{ state | module_positions: state.module_positions |> Map.put(module, module_info),
                                   compile_times: state.compile_times |> Map.put(module, %{ start: DateTime.utc_now(), end: nil, erl: [] })}
                print_pretty_status(state, module)

                # IO.inspect {:s_version, s_version, :module, module}

                del_cache(state.logfile, state.build_error_cache_path, module)

                {:noreply, state}

              # nope, is it "purs compile: No files found using pattern: src/**/*.purs"?
              msg |> String.contains?("No files found using pattern: src/**/*.purs") ->
                {:noreply, state}

              true ->
                # nope, print it
                IO.puts(msg)
                {:noreply, state}
            end
        end
    end
  end

  def handle_info({_port, {:exit_status, exit_status}}, state) do
    msg = "Purs exited unexpectedly with code #{exit_status}"
    IO.puts(msg)
    {:stop, msg, state}
  end

  defp complete_purs_module(state, nil), do: state
  defp complete_purs_module(state, module) do
    state = %{ state |
        erl_steps: state.erl_steps |> Map.put(module, state.erl_steps[module] || 0),
        compile_times:
          state.compile_times
          |> Map.update(module, "err module was not compiled",
          fn times ->
            times
            |> Map.update(:end, nil,
              fn v ->
                case v do
                  nil -> DateTime.utc_now()
                  _ -> v
                end
              end)
          end),
    }
    print_pretty_status(state, module)
    state
  end

  @impl true
  def handle_cast({:recompile, from}, state) do
    case {state.is_compiling, state.caller} do
      {false, {to_reply, waiting}} ->
        do_recompile(%{state | caller: {[from|to_reply], waiting}, is_compiling: true})
      {true, {to_reply, waiting}} ->
        {:noreply, %{state | caller: {to_reply, [from|waiting]}}}
    end
  end

  def handle_cast({:erl_step_complete, module}, state) do
    state = %{ state |
      erl_steps:
        state.erl_steps
        |> Map.put(module, 1 + state.erl_steps[module]),
     compile_times:
       state.compile_times
       |> Map.update(module, "err module was not compiled", fn times -> times |> Map.update(:erl, [], fn l -> [DateTime.utc_now()|l] end) end) }
    print_pretty_status(state, module)
    {:noreply, state}
  end

  def handle_cast({:erl_error, errors}, state) do
    things =
      Enum.map(errors, fn x ->
        # Not state.started_at: the .erl file is rewritten during this compile, and `cache/3` drops errors older than their file.
        x |> Map.put(:kind, :error) |> Map.put(:start_compile_at, DateTime.utc_now())
      end)

    case state.build_error_cache_path do
      nil -> process_warnings_impl(state, things, :wip, :stderr)
      _ -> cache(state.logfile, state.build_error_cache_path, things)
    end

    failed = for %{"moduleName" => m} <- errors, m != nil, do: m

    {:noreply, %{state | erl_error_count: state.erl_error_count + length(errors),
                         erl_failed_modules: Enum.uniq(failed ++ state.erl_failed_modules)}}
  end

  # NOTE[em]: For some reason we can get errors which aren't in a module?? This
  # has happened when trying to import somthing from a file which doesn't exist.
  # `import A (b)` <- If b doesn't exist.
  def handle_cast({:got_error, nil}, state), do: {:noreply, state}
  def handle_cast({:got_error, module}, state) do
    # HACK[em]: We are using erl_steps here for purs error handling. It works surprisingly well though...
    state = %{ state | erl_steps: state.erl_steps |> Map.put(module, :error) }
    print_pretty_status(state, module)
    {:noreply, state}
  end
  def handle_cast({:finish_up, result}, state) do
    state =
      state
      |> update_beam_timestamps()
      |> forget_erl_failed_modules()
      |> save_build_cache()
    process_warnings(state)
    state = strip_errors(state)
    print_elapsed(state)
    # Erlang errors donesn't cause purs to fail, so we surface those issues here.
    result = if result == :ok and state.erl_error_count > 0, do: :err, else: result
    state = state |> reply(result)
    state =
      case System.get_env("PURERLEX_REDUCE_MEMORY") do
        nil -> state
        _ ->
          Port.close(state.port)
          run_purs(state)
      end
    trigger_additional_recompiles(state)
    {:noreply, %{state | is_compiling: false}}
  end

  defp get_beam_timestamps() do
    ps = Path.wildcard("#{Mix.Project.compile_path()}/*@ps.beam")
    foreign = Path.wildcard("#{Mix.Project.compile_path()}/*@foreign.beam")
    for file <- ps ++ foreign do
      [_, erl_module, _] = Regex.run(~r/.*\/(.*)@(ps|foreign)\.beam/, file)
      module =
        erl_module
        |> String.split("_")
        |> Enum.map(fn <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest end)
        |> Enum.join(".")
      {module, file}
    end
    |> Enum.sort()
    |> Enum.group_by(fn {module, _} -> module end, fn {_, file} -> File.stat!(file, time: :posix).mtime end)
  end

  defp update_beam_timestamps(state) do
    beam_timestamps = get_beam_timestamps()
    %{state | build_cache: Map.merge(state.build_cache, beam_timestamps)}
  end

  def strip_errors(state) do
    {errors, warnings} =
      load_warning_cache(state.logfile, state.build_error_cache_path)
      |> Enum.map(fn {m, l} ->
          {{m, l |> Enum.filter(fn thing -> thing.kind === :error end)},
           {m, l |> Enum.filter(fn thing -> thing.kind !== :error end)}}
      end)
      |> Enum.unzip()
      |> then(fn {errors, warnings} ->
        {errors |> Enum.filter(fn {_, l} -> l !== [] end) |> Enum.into(%{}),
         warnings |> Enum.filter(fn {_, l} -> l !== [] end) |> Enum.into(%{})}
      end)

    store_warning_cache(state.build_error_cache_path, warnings)
    %{state | previous_errors: errors }
  end

  # Errors aren't kept in the error cache between compiles (see strip_errors), so make the next compile see these modules as tampered; that purges and rebuilds them, re-running erlc and re-reporting the error.
  defp forget_erl_failed_modules(state) do
    %{state | build_cache: Map.drop(state.build_cache, state.erl_failed_modules)}
  end

  defp save_build_cache(state) do
    File.mkdir_p!(Path.dirname(state.build_cache_path))
    File.write!(state.build_cache_path, :erlang.term_to_binary({@build_cache_version, state.build_cache}, compressed: 1), [:binary])
    state
  end

  @impl true
  def handle_call(:shutdown_compiler, _from, state) do
    port_close(state.port, state)
    {:stop, :normal, state}
  end

  def handle_call(:error_cache, _from, state) do
    {:reply, warnings_to_string(state, false, false), state}
  end

  def handle_call(:error_cache_terse, _from, state) do
    {:reply, warnings_to_string(state, true, false), state}
  end

  def handle_call(:compile_times, _from, state) do
    {:reply, state.compile_times, state}
  end

  def do_recompile(state) do
    IO.puts("Compiling ...")
    started_at = DateTime.utc_now()
    # NOTE[em]: Look through the purs files and map them to their respective
    # modules. We need to do this because the module names may not correspond
    # to the file names.
    available_modules =
      for file <- Path.wildcard(state.purs_files) do
        case Regex.run(~r/(^|\n)module\s+(\S+)/, File.read!(file)) do
          [_, _, module] ->
            {module, file}

          _ ->
            IO.puts(:stderr, "purerlex: failed to find PureScript module declaration in #{file}")
            raise CompileError, file: file, description: "failed to find PureScript module declaration"
        end
      end
      |> Enum.into(%{})

    # NOTE[em]: Read build cache from disk and handle out of date versions
    empty_cache = %{}
    build_cache =
      case File.read(state.build_cache_path) do
        {:ok, contents} ->
          {v, build_cache} = :erlang.binary_to_term(contents)
          case v === @build_cache_version do
            true -> build_cache
            false -> empty_cache
          end
        {:error, :enoent} -> empty_cache
      end
      |> Map.filter(fn {module, _} -> Map.has_key?(available_modules, module) end)

    beam_timestamps = get_beam_timestamps()
    no_source = Map.keys(beam_timestamps) -- Map.keys(available_modules)
    tampered =
      for module <- Map.keys(available_modules) do
        case build_cache[module] do
          nil -> module
          cached ->
            case beam_timestamps[module] === cached do
              true -> nil
              false -> module
            end
        end
      end
      |> Enum.filter(&(&1 !== nil))

    # NOTE[em]: Clean out .beam and .erl files where needed
    case no_source ++ tampered do
      [] ->
        nil
      to_purge ->
        to_purge |> Enum.map(&purge_erl_and_beam/1)
    end

    # NOTE[em]: This is what triggers the compiler
    port_command(state.port, ~c"sdf\n", [], state)

    {:noreply, %{state | build_cache: build_cache,
                         erl_error_count: 0,
                         erl_failed_modules: [],
                         available_modules: available_modules,
                         started_at: started_at }}
  end

  defp purge_erl_and_beam(module_string) do
    # :erlang.display("purging: #{module_string}")
    module_base =
      module_string
      |> String.split(".")
      |> Enum.map(fn s ->
        <<first::utf8, rest::binary>> = s
        String.downcase(<<first::utf8>>) <> rest
      end)
      |> Enum.join("_")
    module = String.to_atom(module_base <> "@ps")
    foreign = String.to_atom(module_base <> "@foreign")
    File.rm_rf!("output/#{module_string}")
    File.rm_rf!(Path.join(Mix.Project.compile_path(), Atom.to_string(module) <> ".beam"))
    File.rm_rf!(Path.join(Mix.Project.compile_path(), Atom.to_string(foreign) <> ".beam"))
    :code.purge(module)
    :code.delete(module)
    :code.purge(foreign)
    :code.delete(foreign)
  end

  ###

  def trigger_recompile(sync_or_async) do
    res =
      case sync_or_async do
        :sync ->
          ref = make_ref()
          # Monitor so we don't wait forever if purs dies and the GenServer goes down.
          case GenServer.whereis(__MODULE__) do
            nil ->
              :err

            pid ->
              mon = Process.monitor(pid)
              GenServer.cast(__MODULE__, {:recompile, {self(), ref}})

              receive do
                {^ref, res} ->
                  Process.demonitor(mon, [:flush])
                  res

                {:DOWN, ^mon, :process, _, _} ->
                  :err
              end
          end
        :async ->
          spawn(fn -> GenServer.cast(__MODULE__, {:recompile, {self(), make_ref()}}) end)
          :ok
      end

    case res do
      :ok ->
        {:ok, []}

      :err ->
        {
          :error,
          [
            %Mix.Task.Compiler.Diagnostic{
              compiler_name: "purserl-mix-compiler",
              details: nil,
              file: "purserl",
              message: "Purs compilation failed.",
              position: nil,
              severity: :error
            }
          ]
        }
    end
  end

  def trigger_exit(pid) do
    res = GenServer.call(pid, :shutdown_compiler)
    res
  end

  ###

  # Compiles and loads an Erlang source file. Failures are reported to the
  # GenServer as errors instead of raised, since this runs in a linked process.
  def compile_erlang(source, module_name, logfile, retries \\ 0) do
    try do
      do_compile_erlang(source, module_name, logfile, retries)
    rescue
      e ->
        report_erlang_errors(source, module_name, [{1, 1, Exception.format(:error, e, __STACKTRACE__)}])
    end

    case module_name do
      nil -> nil
      _ -> GenServer.cast(__MODULE__, {:erl_step_complete, module_name})
    end
  end

  defp do_compile_erlang(source, module_name, logfile, retries) do
    log("compile_erlang", {source, retries}, logfile)

    source = Path.relative_to_cwd(source) |> String.to_charlist()

    erlc_options = Mix.Project.config() |> Keyword.get(:erlc_options, [])

    # No extra compiler process: we are already in our own process, and the heap setting only applies to this one.
    case :compile.file(source, [:binary, :debug_info, :return_warnings, :return_errors, :no_spawn_compiler_process] ++ erlc_options) do
      {:ok, module, binary, warnings} ->
        # NOTE[em]: When using the :binary option the compiler does not write
        # the beam files itself, so we handle that here.
        base = source |> Path.basename() |> Path.rootname()
        target_path = Path.join(Mix.Project.compile_path(), base <> ".beam")
        File.write!(target_path, binary)

        log(
          "compile_erlang:compiled_ok",
          {source, retries, target_path, "warnings", warnings},
          logfile
        )

        unless already_loaded?(module, binary) do
          {:module, ^module} = :code.load_binary(module, source, binary)
        end

        log("compile_erlang:loaded", {source, retries, target_path}, logfile)

      err ->
        log("compile_erlang:not-ok", {source, retries, err}, logfile)

        # Genuine compile errors are deterministic; only retry briefly in case we raced with the file being written.
        max_retries = if match?({:error, _, _}, err), do: 2, else: 10

        if retries < max_retries do
          sleep_time = 100 + retries * 100
          Process.sleep(sleep_time)
          do_compile_erlang(source, module_name, logfile, retries + 1)
        else
          report_erlang_errors(source, module_name, erlang_error_entries(err))
        end
    end
  end

  # Reloading a loaded module makes code_server purge its old code, which gets very slow in a long-running VM; skip identical code.
  defp already_loaded?(module, binary) do
    with true <- :erlang.module_loaded(module),
         {:ok, {^module, md5}} <- :beam_lib.md5(binary) do
      module.module_info(:md5) == md5
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  # [{line, column, message}]
  defp erlang_error_entries({:error, errors, _warnings}) do
    entries =
      for {_file, infos} <- errors, {location, mod, desc} <- infos do
        {line, column} =
          case location do
            line when is_integer(line) -> {line, 1}
            {line, column} -> {line, column}
            _ -> {1, 1}
          end

        {max(line, 1), max(column, 1), IO.chardata_to_string(mod.format_error(desc))}
      end

    if entries == [], do: [{1, 1, "Erlang compiler failed with no error messages"}], else: entries
  end

  defp erlang_error_entries(err), do: [{1, 1, "Erlang compiler failed to run: " <> inspect_full(err)}]

  # Reports the errors in the same shape as purs errors, so they get cached, printed with a source snippet, and fail the build.
  defp report_erlang_errors(source, module_name, entries) do
    file = source |> to_string() |> Path.relative_to_cwd()

    errors =
      for {line, column, message} <- entries do
        %{
          "allSpans" => [%{"name" => file, "start" => [line, column], "end" => [line, column]}],
          "errorCode" => "ErlangCompileError",
          "errorLink" => "",
          "filename" => file,
          "message" => "  " <> String.replace(message, "\n", "\n  ") <> "\n",
          "moduleName" => module_name,
          "position" => %{
            "startLine" => line,
            "startColumn" => column,
            "endLine" => line,
            "endColumn" => column
          },
          "suggestion" => nil
        }
      end

    GenServer.cast(__MODULE__, {:erl_error, errors})
  end

  def inspect_full(contents, opts \\ []) do
    inspect(contents, [width: :infinity, printable_limit: :infinity, limit: :infinity] ++ opts)
  end

  def extract_purs_cmd(line) do
    split_str = "Running command: `purs compile"

    [_debug, args_with_end] = line |> String.split(split_str, parts: 2)
    [args, _end] = args_with_end |> String.split("`", parts: 2)
    # [drathier]: trim_leading to allow easier searching in logfiles
    {:ok, "purs compile " <> String.trim_leading(args, " ")}
  end

  def cache(logfile, cache_file, things) do
    db = Map.new()
    db = things |> List.foldl(db, fn x, acc -> merge(logfile, x, acc) end)

    warns = load_warning_cache(logfile, cache_file)

    ignore_mtime =
      not Enum.member?(["", "0", "false"], System.get_env("PURERLEX_IGNORE_MTIME", ""))

    merged =
      Map.merge(warns, db)
      |> Enum.map(fn {k, v} ->
        {k,
         v
         |> Enum.filter(fn thing ->
           # NOTE[et]: This isn't a perfect solution. If your texteditor `touches` your files having the file open might trigger a recompile. This means the cache now misses some warnings - but all warnings it shows are relevant. I think this is an improvement to what we had before where warnings *might* be relevant. I personally prefer this behavior.
           ignore_mtime ||
             case File.stat(Map.get(thing, "filename") || "dummy", [{:time, :posix}]) do
               # If the warning is from a compilation that started after the file was modified - we keep it
               {:ok, %{mtime: t}} ->
                 t <= DateTime.to_unix(thing.start_compile_at)

               # If we can't read it - no one else can either so just remove the warning to avoid false positives
               _ ->
                 false
             end
         end)}
      end)
      |> Map.new()

    store_warning_cache(cache_file, merged)

    # keys = merged |> Map.keys()
    # IO.inspect {:purserl_cache, keys, merged}
    merged
  end

  def del_cache(logfile, cache_file, key) do
    warns = load_warning_cache(logfile, cache_file)
    merged = warns |> Map.delete(key)
    store_warning_cache(cache_file, merged)

    # keys = merged |> Map.keys()
    # IO.inspect {:purserl_cache_del, key, keys, merged}
    merged
  end

  def load_warning_cache(_logfile, nil), do: %{}

  def load_warning_cache(logfile, path) do
    case File.read(path) do
      {:ok, ""} ->
        %{}

      {:ok, res} ->
        :erlang.binary_to_term(res)

      {:error, :enoent} ->
        %{}

      {:error, err} ->
        runtime_bug(logfile, {:purserl_load_warning_cache_file_error, err})
        %{}
    end
  end

  def store_warning_cache(nil, _), do: nil

  def store_warning_cache(path, things) do
    data = :erlang.term_to_binary(things)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, data)
  end

  def get_filename(logfile, thing) do
    module_from_first_span =
      thing |> Map.get("allSpans", nil) |> List.first(%{}) |> Map.get("name", nil)

    moduleName = Map.get(thing, "moduleName", nil) || module_from_first_span

    if moduleName != nil do
      moduleName
    else
      path = Map.get(thing, "filename", nil)

      try do
        path
        |> String.split("src/", parts: 2)
        # |> IO.inspect(label: "src/")
        |> (fn [_, a] -> a end).()
        |> String.split(".purs", parts: 2)
        # |> IO.inspect(label: ".purs")
        |> (fn [a, _] -> a end).()
        |> String.replace("/", ".")
      rescue
        e in FunctionClauseError ->
          runtime_bug(logfile, {:get_filename, e, thing})
          # IO.inspect {:get_filename, thing, Map.keys(thing), module_from_first_span}
          "<missing-filename>"
      end
    end
  end

  def merge(logfile, thing, db) do
    name = get_filename(logfile, thing)
    # [drathier]: TODO hotfix while debugging, ignore all spago errors and warnings even in cache
    if name |> String.starts_with?(".spago") do
      db
    else
      existing = Map.get(db, name, [])
      Map.put(db, name, [thing] ++ existing)
    end
  end

  def warnings_to_string(state, terse \\ false, color \\ false) do
    things = load_warning_cache(state.logfile, state.build_error_cache_path)
             |> Map.merge(state.previous_errors, fn _, a, b -> a ++ b end)
             |> Map.values()
             |> Enum.reduce([], fn a, b -> a ++ b end)
             |> Enum.uniq() # |> IO.inspect(label: "things3")

    {:ok, pid} = StringIO.open("")
    process_warnings_impl(state, things, :done, pid, terse, color)
    {:ok, {_, output}} = StringIO.close(pid)
    String.trim(output)
  end

  def process_warnings(state), do: process_warnings(state, [], [], :done)
  def process_warnings(state, warnings, errors, done_or_wip) do
    things =
      (errors
       |> Enum.map(fn x ->
         x |> Map.put(:kind, :error) |> Map.put(:start_compile_at, state.started_at)
       end)) ++
        (warnings
         |> Enum.map(fn x ->
           x |> Map.put(:kind, :warning) |> Map.put(:start_compile_at, state.started_at)
         end))

    things =
      cache(state.logfile, state.build_error_cache_path, things)
      |> Map.values()
      |> Enum.reduce([], fn a, b -> a ++ b end)
      |> Enum.uniq()

    case {state.build_error_cache_path, done_or_wip} do
      # [drathier]: build cache is disabled; print warnings as we go on :wip
      {nil, :wip} -> process_warnings_impl(state, things, done_or_wip, :stderr)

      # [drathier]: build cache is enabled; store warnings, and we'll print them when the build is all :done
      {_build_error_cache, :done} -> process_warnings_impl(state, things, done_or_wip, :stderr)
      {_build_error_cache, :wip} -> :wip
    end
  end

  def process_warnings_impl(state, things, done_or_wip, device, terse \\ nil, color \\ true) do
    # warnings = [
    #  %{
    #    "allSpans" => [
    #      %{"end" => [22, 12], "name" => "lib/Shell.purs", "start" => [22, 1]}
    #    ],
    #    "errorCode" => "MissingTypeDeclaration",
    #    "errorLink" => "https://github.com/purescript/documentation/blob/master/errors/MissingTypeDeclaration.md",
    #    "filename" => "lib/Shell.purs",
    #    "message" =>
    #      "  No type declaration was provided for the top-level declaration of asdf.\n  It is good practice to provide type declarations as a form of documentation.\n  The inferred type of asdf was:\n\n    Int\n\n\nin value declaration asdf\n",
    #    "moduleName" => "Shell",
    #    "position" => %{
    #      "endColumn" => 12,
    #      "endLine" => 22,
    #      "startColumn" => 1,
    #      "startLine" => 22
    #    },
    #    "suggestion" => %{
    #      "replaceRange" => %{
    #        "endColumn" => 1,
    #        "endLine" => 22,
    #        "startColumn" => 1,
    #        "startLine" => 22
    #      },
    #      "replacement" => "asdf :: Int\n\n"
    #    }
    #  }
    # ]

    not_in_spago =
      things
      |> Enum.filter(fn x ->
        case x do
          %{"filename" => ".spago/" <> _} -> false
          # [fh]: we sometimes get null filenames from compiler; whyyyy?
          %{"filename" => nil} -> false
          _ -> true
        end
      end)
      |> Enum.map(fn x ->
        case x do
          %{
            "filename" => _filename,
            "position" => nil
          } ->
            Map.put(x, "position", %{
              "startColumn" => 0,
              "startLine" => 0,
              "endColumn" => 0,
              "endLine" => 0
            })

          _ ->
            x
        end
      end)
      |> Enum.sort_by(fn x ->
        %{
          "filename" => filename,
          "position" => %{
            "startColumn" => start_column,
            "startLine" => start_line,
            "endColumn" => end_column,
            "endLine" => end_line
          }
        } = x

        {error_kind_ord(state.logfile, x), filename, start_line, start_column, end_line,
         end_column}
      end)

    file_contents_map =
      not_in_spago
      |> Enum.map(fn x -> x["filename"] end)
      |> Enum.sort()
      |> Enum.dedup()
      |> List.foldl(%{}, fn filename, acc ->
        case Map.get(acc, filename) do
          nil ->
            case File.read(filename) do
              {:ok, content} ->
                Map.put(acc, filename, content)

              {:error, err} ->
                runtime_bug(
                  state.logfile,
                  {"Failed to read file contents when writing warning", filename, err}
                )

                ""
            end

          _ ->
            acc
        end
      end)

    with_file_contents =
      not_in_spago
      |> Enum.map(fn x -> Map.put(x, :file_contents_before, file_contents_map[x["filename"]]) end)

    should_be_fixed_automatically =
      if done_or_wip == :wip ||
           Enum.member?(["", "0", "false"], System.get_env("PURERLEX_FIX", "")) do
        []
      else
        with_file_contents
        |> Enum.filter(fn a -> can_be_fixed_automatically?(state.logfile, a) end)
      end

    reverse_sorted_applications =
      should_be_fixed_automatically
      |> Enum.sort_by(fn %{
                           "suggestion" => %{
                             "replaceRange" => %{
                               "startColumn" => start_column,
                               "startLine" => start_line,
                               "endColumn" => end_column,
                               "endLine" => end_line
                             }
                           }
                         } ->
        {start_line, start_column, end_line, end_column}
      end)
      |> Enum.reverse()

    reverse_sorted_applications
    |> Enum.map(fn x -> apply_suggestion(x, state) end)

    terse =
      case terse do
        nil -> not Enum.member?(["", "0", "false"], System.get_env("PURERLEX_TERSE", ""))
        _ -> terse
      end

    to_print =
      with_file_contents
      |> Enum.flat_map(fn x ->
        case error_kind(state.logfile, x) do
          :ignore ->
            []

          :warn_msg ->
            []

          :warn_fixable ->
            [{x, format_warning_or_error(state, terse, color, :warn_fixable, x)}]

          :warn_no_autofix ->
            [{x, format_warning_or_error(state, terse, color, :warn_no_autofix, x)}]

          :error ->
            [{x, format_warning_or_error(state, terse, color, :error, x)}]
        end
      end)

    to_print
    |> Enum.chunk_by(fn {x, _} -> x["filename"] end)
    |> Enum.map(fn chunk ->
      chunk
      |> Enum.map(fn {_, text} ->
        log("print_err_warn_to_stdout", {text}, state.logfile)
        IO.puts(device, text)
      end)
    end)
  end

  def mid_pad(pad, prefix, suffix) do
    count = 120 - String.length(prefix) - String.length(suffix)
    prefix <> String.duplicate(pad, max(10, count)) <> suffix
  end

  def c(color, style, text) do
    IO.ANSI.format([style, text], color) |> IO.iodata_to_binary()
  end

  def strip_ansi_unless(text, true), do: text
  def strip_ansi_unless(text, false), do: String.replace(text, ~r/\e\[[0-9;]*m/, "")

  def format_warning_or_error(
        state,
        terse,
        color,
        kind,
        inp
      ) do
    case inp do
      %{
        # "allSpans" => [
        #  %{"end" => ~c"$\f", "name" => "lib/Shell.purs", "start" => [36, 1]}
        # ],
        :file_contents_before => old_content,
        "allSpans" => all_spans,
        # "CycleInDeclaration"
        "errorCode" => error_code,
        "errorLink" => _,
        # "lib/Shell.purs"
        "filename" => filename,
        :kind => _,
        # "  The value of qwer is undefined here, so this reference is not allowed.\n"
        "message" => message,
        # nil
        "moduleName" => module_name,
        "position" => %{
          "endColumn" => _,
          "endLine" => _,
          "startColumn" => _,
          "startLine" => _
        },
        "suggestion" => _
      } ->
        modu = c(color, :magenta, module_name || filename)

        max_lines_of_context =
          System.get_env("PURERLEX_MAX_LINES_OF_CONTEXT", "10")
          |> String.trim_trailing()
          |> String.to_integer()

        start_line =
          all_spans
          |> Enum.find_value(0, fn inp ->
            case inp do
              %{"start" => [start_line, _]} -> start_line
              _ -> nil
            end
          end)

        snippets =
          all_spans
          |> Enum.map(fn inp ->
            case inp do
              %{
                "name" => _,
                "start" => [start_line, start_column],
                "end" => [end_line, end_column]
              } ->
                lines = old_content |> String.split("\n")

                pre = lines |> Enum.slice(0..(start_line - 2)//1) |> Enum.take(-state.ctx_lines_above)
                focus = lines |> Enum.slice((start_line - 1)..(end_line - 1)//1)
                post = lines |> Enum.slice(end_line..length(lines)//1) |> Enum.take(state.ctx_lines_below)

                prefix = get_common_line_prefix(pre ++ Enum.take(focus ++ post, max_lines_of_context))

                focus =
                  case length(focus) do
                    0 -> []
                    1 ->
                      focus
                      |> List.update_at(0, fn s ->
                        {init, aftr} = String.split_at(s, end_column)
                        {before, middle} = String.split_at(init, start_column - 1)
                        before <> c(color, :yellow, middle) <> aftr
                      end)
                    _ ->
                      first = List.first(focus) |> then(fn s -> {before, aftr} = String.split_at(s, start_column - 1); before <> c(color, :yellow, aftr) end)
                      middle = focus |> Enum.slice(1..-2//1) |> Enum.map(fn s -> c(color, :yellow, s) end)
                      last = List.last(focus) |> then(fn s -> {before, aftr} = String.split_at(s, end_column); c(color, :yellow, before) <> aftr  end)
                      [first] ++ middle ++ [last]
                  end

                code_snippet_with_context =
                  (pre ++ Enum.take(focus ++ post, max_lines_of_context))
                  |> Enum.map(fn l -> c(color, :yellow, "  | ") <> String.replace(l, prefix, "", global: false) end)
                  |> Enum.join("\n")

                "  " <> format_path_with_line(color, filename, start_line) <> "\n" <> code_snippet_with_context

              _ ->
                runtime_bug(
                  state.logfile,
                  {"###", "UNEXPECTED_SNIPPET_FORMAT",
                   "please post this dump to the purerlex developers at https://github.com/drathier/purerlex/issues/new",
                   kind, inp}
                )

                ""
            end
          end)

        tag =
          case kind do
            :warn_fixable ->
              if Enum.member?(["", "0", "false"], System.get_env("PURERLEX_FIX", "")) do
                c(color, :yellow, "Fixable")
              else
                c(color, :green, "Fixed")
              end

            :warn_no_autofix ->
              c(color, :yellow, "Warning")

            :error ->
              c(color, :red, "Error")

            _ ->
              runtime_bug(
                state.logfile,
                {"###", "UNEXPECTED_ERROR_KIND",
                 "please post this dump to the purerlex developers at https://github.com/drathier/purerlex/issues/new",
                 kind, inp}
              )

              ""
          end

        short_tag =
          case kind do
            :warn_fixable ->
              if Enum.member?(["", "0", "false"], System.get_env("PURERLEX_FIX", "")) do
                c(color, :yellow, "X")
              else
                c(color, :green, "F")
              end

            :warn_no_autofix ->
              c(color, :yellow, "W")

            :error ->
              c(color, :red, "E")

            _ ->
              runtime_bug(
                state.logfile,
                {"###", "UNEXPECTED_ERROR_KIND",
                 "please post this dump to the purerlex developers at https://github.com/drathier/purerlex/issues/new",
                 kind, inp}
              )

              ""
          end

        if terse do
          short_tag <>
            " " <>
            c(color, :cyan, error_code) <> " " <> format_path_with_line(color, filename, start_line)
        else
          (c(color, :cyan, error_code) <> " " <> tag <> " " <> modu <> "\n") <>
            "\n" <>
            Enum.join(snippets, "\n") <>
            "\n\n" <>
            (message |> strip_ansi_unless(color) |> add_prefix_if_missing("  ") |> syntax_highlight_indentex_lines("    ")) <>
            "\n"
        end

      _ ->
        runtime_bug(
          state.logfile,
          {"###", "UNEXPECTED_WARN_FORMAT",
           "please post this dump to the purerlex developers at https://github.com/drathier/purerlex/issues/new",
           kind, inp}
        )

        ""
    end
  end

  def get_common_line_prefix(things, count \\ 1)
  def get_common_line_prefix([], _), do: ""
  def get_common_line_prefix(things, count) when is_list(things) do
    p = (for _ <- 0..(count - 1)//1, do: " ") |> Enum.join("")
    prefixes =
      things
      |> Enum.filter(fn x -> x |> String.starts_with?(p) end)
      |> length()

    case prefixes == length(things) do
      true ->
        get_common_line_prefix(things, count + 1)

      false ->
        p |> String.slice(0..-2//1)
    end
  end

  def format_path_with_line(color, path, line) do
    c(color, :magenta, if(line, do: path <> ":" <> "#{line}", else: path))
  end

  def prefix_lines_skipping_first(str, prefix) do
    str
    |> String.split("\n")
    |> Enum.map(fn x -> prefix <> x end)
    |> Enum.join("\n")
    |> String.replace_prefix(prefix, "")
  end

  def take_lines(str, lines) do
    str
    |> String.split("\n")
    |> Enum.take(lines)
    |> Enum.join("\n")
  end

  def prefix_all_lines(str, prefix) do
    str
    |> String.split("\n")
    |> Enum.map(fn x -> prefix <> x end)
    |> Enum.join("\n")
  end

  def strip_prefix_all_lines(str, unwanted_prefix) do
    ("\n" <> str)
    |> String.replace("\n" <> unwanted_prefix, "\n")
    |> String.slice(1..-1//1)
  end

  def add_prefix_if_missing(str, prefix) do
    str
    |> String.split("\n")
    |> Enum.map(fn x ->
      cond do
        x |> String.starts_with?(prefix) ->
          x

        true ->
          prefix <> x
      end
    end)
    |> Enum.join("\n")
  end

  def syntax_highlight_indentex_lines(str, _prefix) do
    str
  end

  def syntax_highlight_indentex_lines2(str, prefix) do
    str
    |> String.split("\n")
    |> Enum.map(fn x ->
      cond do
        x |> String.starts_with?(prefix) ->
          prefixless = x |> String.trim_leading(prefix)
          prefix_row = x |> String.slice(0..(-String.length(prefixless) - 1))
          prefix_row <> hacky_syntax_highlight(x)

        true ->
          x
      end
    end)
    |> Enum.join("\n")
  end

  def hacky_syntax_highlight(str) do
    purescript_keywords = [
      "∀",
      "forall",
      "ado",
      "as",
      "case",
      "class",
      "data",
      "derive",
      "do",
      "else",
      "false",
      "foreign",
      "hiding",
      "import",
      "if",
      "in",
      "infix",
      "infixl",
      "infixr",
      "instance",
      "let",
      "module",
      "newtype",
      "nominal",
      "phantom",
      "of",
      "representational",
      "role",
      "then",
      "true",
      # "type", # false positives
      "where"
    ]

    purescript_infix_operator_characters =
      "!#€%&/()=?©@£$∞§|[]≈±¡”¥¢‰{}≠¿'*¨^<>-,:;\\"
      |> String.split("")
      |> Enum.filter(fn x -> x != "" end)

    tokenize(purescript_infix_operator_characters, str)
    |> Enum.filter(fn x -> x != "" end)
    |> Enum.map(fn x ->
      cond do
        Enum.member?(purescript_keywords, x) ->
          Color.yellow() <> x <> Color.reset()

        x
        |> String.split("")
        |> Enum.filter(fn c -> c != "" end)
        |> Enum.all?(fn c -> Enum.member?(purescript_infix_operator_characters, c) end) ->
          Color.magenta() <> x <> Color.reset()

        String.first(String.trim(x)) == "\"" ->
          Color.green() <> x <> Color.reset()

        String.first(x) == String.upcase(String.first(x)) ->
          Color.cyan() <> x <> Color.reset()

        true ->
          x
      end
    end)
    |> Enum.join("")
  end

  def tokenize(purescript_infix_operator_characters, str, kind \\ nil, curr \\ [], acc \\ []) do
    {next_kind, ch, rest} =
      case str do
        # enter quote
        <<"\"", rest::binary>> when kind != :quote ->
          {:quote, "\"", rest}

        <<"\"", rest::binary>> when kind != :quote ->
          {:quote, "\"", rest}

        # quoted strings and escape sequences
        <<"\\", c2::binary-size(1), rest::binary>> when kind == :quote ->
          {:quote, "\\" <> c2, rest}

        # end quote
        <<"\"", rest::binary>> when kind == :quote ->
          {:end_quote, "\"", rest}

        # non-quote
        <<c::binary-size(1)>> <> rest ->
          cond do
            kind == :quote ->
              {:quote, c, rest}

            # other
            c |> String.trim() != c ->
              {:space, c, rest}

            Enum.member?(purescript_infix_operator_characters, c) ->
              {:op, c, rest}

            true ->
              {:word, c, rest}
          end

        "" ->
          {:done, "", ""}
      end

    cond do
      curr == [] && next_kind == :done ->
        # all done
        Enum.reverse(acc) |> Enum.filter(fn c -> c != "" end)

      next_kind == :quote || next_kind == :end_quote ->
        # append to curr and move on
        tokenize(purescript_infix_operator_characters, rest, next_kind, [ch | curr], acc)

      next_kind == :done || next_kind != kind ->
        # move curr into acc
        tokenize(purescript_infix_operator_characters, str, next_kind, [], [
          Enum.reverse(curr) |> Enum.join("") | acc
        ])

      next_kind == kind ->
        # append to curr
        tokenize(purescript_infix_operator_characters, rest, next_kind, [ch | curr], acc)
    end
  end

  def parse_out_span(%{
        :file_contents_before => old_content,
        :start_line => start_line,
        :start_column => start_column,
        :end_line => end_line,
        :end_column => end_column
      }) do
    r_prefix_lines = "(?<prefix_lines>(([^\n]*\n){#{start_line - 1}}))"
    r_prefix_columns = "(?<prefix_columns>(.{#{start_column - 1}}))"
    r_infix_lines = "(?<infix_lines>(([^\n]*\n){#{end_line - start_line}}))"
    r_infix_columns = "(?<infix_columns>(.{#{end_column - start_column}}))"
    r_suffix_columns = "(?<suffix_columns>[^\n]*)"
    r_suffix_lines = "(?<suffix_lines>[\\S\\s]*)"

    r =
      r_prefix_lines <>
        r_prefix_columns <>
        r_infix_lines <>
        r_infix_columns <>
        r_suffix_columns <>
        r_suffix_lines

    case Regex.named_captures(Regex.compile!(r, [:unicode]), old_content) do
      nil ->
        %{
          "prefix_lines" => "",
          "prefix_columns" => "",
          "infix_lines" => "Failed to parse out error snippet",
          "infix_columns" => "",
          "suffix_columns" => "",
          "suffix_lines" => ""
        }

      v ->
        v
    end
  end

  def can_be_fixed_automatically?(logfile, x) do
    error_kind(logfile, x) == :warn_fixable
  end

  def error_kind_ord(logfile, x) do
    case error_kind(logfile, x) do
      :warn_msg ->
        1

      :ignore ->
        1

      :warn_fixable ->
        2

      :warn_no_autofix ->
        3

      :error ->
        4
    end
  end

  def error_kind(logfile, x) do
    # :ignore
    # :warn_fixable
    # :warn_no_autofix
    # :error
    case x do
      # warn fixable
      %{"errorCode" => "UnusedImport", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{"errorCode" => "DuplicateImport", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{"errorCode" => "UnusedExplicitImport", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{"errorCode" => "UnusedDctorImport", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{
        "errorCode" => "UnusedDctorExplicitImport",
        "suggestion" => %{"replacement" => _replacement}
      } ->
        :warn_fixable

      %{
        "errorCode" => "ImplicitQualifiedImport",
        "suggestion" => %{"replacement" => _replacement}
      } ->
        :ignore

      %{"errorCode" => "HidingImport", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{"errorCode" => "MissingTypeDeclaration", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{"errorCode" => "MissingKindDeclaration", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{"errorCode" => "WarningParsingModule", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      # suggestion is not always present for some reason
      %{"errorCode" => "UnusedTypeVar", "suggestion" => %{"replacement" => _replacement}} ->
        :warn_fixable

      %{"errorCode" => "UnusedTypeVar"} ->
        :warn_no_autofix

      %{"errorCode" => "UserDefinedWarning"} ->
        :warn_no_autofix

      %{"errorCode" => "UnusedDeclaration"} ->
        :warn_no_autofix

      %{"errorCode" => "UnusedFFIImplementations"} ->
        :warn_no_autofix

      %{"errorCode" => "UnusedName"} ->
        :warn_no_autofix

      %{"errorCode" => "MissingKindDeclaration"} ->
        :warn_no_autofix

      %{"errorCode" => "MissingNewtypeSuperclassInstance"} ->
        :warn_no_autofix

      %{"errorCode" => "MissingTypeDeclaration"} ->
        :warn_no_autofix

      %{"errorCode" => "ShadowedName"} ->
        :warn_no_autofix

      %{"errorCode" => "ImplicitImport", "suggestion" => %{"replacement" => replacement}} ->
        cond do
          replacement |> String.starts_with?("import Joe") ->
            :ignore

          replacement |> String.starts_with?("import Prelude") ->
            :ignore

          true ->
            :warn_no_autofix
        end

      # warn without autofix
      %{"errorCode" => "ScopeShadowing", "message" => message} ->
        cond do
          message |> String.contains?("import Joe") ->
            :ignore

          message |> String.contains?("import Prelude") ->
            :ignore

          true ->
            :warn_no_autofix
        end

      %{"errorCode" => "ShadowedTypeVar", "filename" => filename} ->
        cond do
          filename |> String.contains?("Data/Veither.purs") ->
            :ignore

          filename |> String.contains?("Vendor") ->
            :ignore

          true ->
            :warn_no_autofix
        end

      %{"errorCode" => "ImplicitQualifiedImportReExport"} ->
        :warn_no_autofix

      %{"errorCode" => "HiddenConstructors"} ->
        :ignore

      # ignored
      %{"errorCode" => "WildcardInferredType"} ->
        :ignore

      %{"errorCode" => "AdditionalProperty"} ->
        :error

      %{"errorCode" => "AmbiguousTypeVariables"} ->
        :error

      %{"errorCode" => "ArgListLengthsDiffer"} ->
        :error

      %{"errorCode" => "CannotDefinePrimModules"} ->
        :error

      %{"errorCode" => "CannotDerive"} ->
        :error

      %{"errorCode" => "CannotSkipTypeApplication"} ->
        :error

      %{"errorCode" => "InvalidFFIArity"} ->
        :error

      %{"errorCode" => "CannotDeriveInvalidConstructorArg"} ->
        :error

      %{"errorCode" => "CannotDeriveNewtypeForData"} ->
        :error

      %{"errorCode" => "CannotFindDerivingType"} ->
        :error

      %{"errorCode" => "CannotGeneralizeRecursiveFunction"} ->
        :error

      %{"errorCode" => "CannotUseBindWithDo"} ->
        :error

      %{"errorCode" => "CaseBinderLengthDiffers"} ->
        :error

      %{"errorCode" => "ClassInstanceArityMismatch"} ->
        :error

      %{"errorCode" => "ConstrainedTypeUnified"} ->
        :error

      %{"errorCode" => "CycleInDeclaration"} ->
        :error

      %{"errorCode" => "CycleInKindDeclaration"} ->
        :error

      %{"errorCode" => "CycleInModules"} ->
        :error

      %{"errorCode" => "CycleInTypeClassDeclaration"} ->
        :error

      %{"errorCode" => "CycleInTypeSynonym"} ->
        :error

      %{"errorCode" => "DeclConflict"} ->
        :error

      %{"errorCode" => "DeprecatedFFICommonJSModule"} ->
        :error

      %{"errorCode" => "DeprecatedFFIPrime"} ->
        :error

      %{"errorCode" => "DuplicateExportRef"} ->
        :error

      %{"errorCode" => "DuplicateImport"} ->
        :error

      %{"errorCode" => "DuplicateImportRef"} ->
        :error

      %{"errorCode" => "DuplicateInstance"} ->
        :error

      %{"errorCode" => "DuplicateLabel"} ->
        :error

      %{"errorCode" => "DuplicateModule"} ->
        :error

      %{"errorCode" => "DuplicateRoleDeclaration"} ->
        :error

      %{"errorCode" => "DuplicateSelectiveImport"} ->
        :warn_no_autofix

      %{"errorCode" => "DuplicateTypeArgument"} ->
        :error

      %{"errorCode" => "DuplicateTypeClass"} ->
        :error

      %{"errorCode" => "DuplicateValueDeclaration"} ->
        :error

      %{"errorCode" => "ErrorParsingModule"} ->
        :error

      %{"errorCode" => "ErrorParsingFFIModule"} ->
        :error

      %{"errorCode" => "EscapedSkolem"} ->
        :error

      %{"errorCode" => "ExpectedType"} ->
        :error

      %{"errorCode" => "ExpectedTypeConstructor"} ->
        :error

      %{"errorCode" => "ExpectedWildcard"} ->
        :error

      %{"errorCode" => "ExportConflict"} ->
        :error

      %{"errorCode" => "ExprDoesNotHaveType"} ->
        :error

      %{"errorCode" => "ExtraneousClassMember"} ->
        :error

      %{"errorCode" => "FileIOError"} ->
        :error

      %{"errorCode" => "HidingImport"} ->
        :error

      %{"errorCode" => "HoleInferredType"} ->
        :error

      %{"errorCode" => "ImportHidingModule"} ->
        :error

      %{"errorCode" => "IncompleteExhaustivityCheck"} ->
        :error

      %{"errorCode" => "IncorrectAnonymousArgument"} ->
        :error

      %{"errorCode" => "IncorrectConstructorArity"} ->
        :error

      %{"errorCode" => "InfiniteKind"} ->
        :error

      %{"errorCode" => "InfiniteType"} ->
        :error

      %{"errorCode" => "IntOutOfRange"} ->
        :error

      %{"errorCode" => "InternalCompilerError"} ->
        :error

      %{"errorCode" => "InvalidCoercibleInstanceDeclaration"} ->
        :error

      %{"errorCode" => "InvalidDerivedInstance"} ->
        :error

      %{"errorCode" => "InvalidDoBind"} ->
        :error

      %{"errorCode" => "InvalidDoLet"} ->
        :error

      %{"errorCode" => "InvalidFFIIdentifier"} ->
        :error

      %{"errorCode" => "InvalidInstanceHead"} ->
        :error

      %{"errorCode" => "InvalidNewtype"} ->
        :error

      %{"errorCode" => "InvalidNewtypeInstance"} ->
        :error

      %{"errorCode" => "InvalidOperatorInBinder"} ->
        :error

      %{"errorCode" => "KindsDoNotUnify"} ->
        :error

      %{"errorCode" => "MissingClassMember"} ->
        :error

      %{"errorCode" => "MissingFFIImplementations"} ->
        :error

      %{"errorCode" => "MissingFFIModule"} ->
        :error

      %{"errorCode" => "MixedAssociativityError"} ->
        :error

      %{"errorCode" => "ModuleNotFound"} ->
        :error

      %{"errorCode" => "MultipleTypeOpFixities"} ->
        :error

      %{"errorCode" => "MultipleValueOpFixities"} ->
        :error

      %{"errorCode" => "NameIsUndefined"} ->
        :error

      %{"errorCode" => "NoInstanceFound"} ->
        :error

      %{"errorCode" => "NonAssociativeError"} ->
        :error

      %{"errorCode" => "OrphanInstance"} ->
        :error

      %{"errorCode" => "OrphanKindDeclaration"} ->
        :error

      %{"errorCode" => "OrphanRoleDeclaration"} ->
        :error

      %{"errorCode" => "OrphanTypeDeclaration"} ->
        :error

      %{"errorCode" => "OverlappingArgNames"} ->
        :error

      %{"errorCode" => "OverlappingInstances"} ->
        :error

      %{"errorCode" => "OverlappingNamesInLet"} ->
        :error

      %{"errorCode" => "OverlappingPattern"} ->
        :error

      %{"errorCode" => "PartiallyAppliedSynonym"} ->
        :error

      %{"errorCode" => "PossiblyInfiniteCoercibleInstance"} ->
        :error

      %{"errorCode" => "PossiblyInfiniteInstance"} ->
        :error

      %{"errorCode" => "PropertyIsMissing"} ->
        :error

      %{"errorCode" => "PurerlError"} ->
        :error

      %{"errorCode" => "QuantificationCheckFailureInKind"} ->
        :error

      %{"errorCode" => "QuantificationCheckFailureInType"} ->
        :error

      %{"errorCode" => "RedefinedIdent"} ->
        :error

      %{"errorCode" => "RoleDeclarationArityMismatch"} ->
        :error

      %{"errorCode" => "RoleMismatch"} ->
        :error

      %{"errorCode" => "ScopeConflict"} ->
        :error

      %{"errorCode" => "TransitiveDctorExportError"} ->
        :error

      %{"errorCode" => "TransitiveExportError"} ->
        :error

      %{"errorCode" => "TypesDoNotUnify"} ->
        :error

      %{"errorCode" => "TypeRowsDoNotUnify"} ->
        :error

      %{"errorCode" => "UndefinedTypeVariable"} ->
        :error

      %{"errorCode" => "UnknownClass"} ->
        :error

      %{"errorCode" => "UnknownExport"} ->
        :error

      %{"errorCode" => "UnknownExportDataConstructor"} ->
        :error

      %{"errorCode" => "UnknownImport"} ->
        :error

      %{"errorCode" => "UnknownImportDataConstructor"} ->
        :error

      %{"errorCode" => "UnknownName"} ->
        :error

      %{"errorCode" => "UnnecessaryFFIModule"} ->
        :error

      %{"errorCode" => "UnnecessaryUnitDiscard"} ->
        :error

      %{"errorCode" => "UnsupportedFFICommonJSExports"} ->
        :error

      %{"errorCode" => "UnsupportedFFICommonJSImports"} ->
        :error

      %{"errorCode" => "UnsupportedRoleDeclaration"} ->
        :error

      %{"errorCode" => "UnsupportedTypeInKind"} ->
        :error

      %{"errorCode" => "UnusableDeclaration"} ->
        :error

      %{"errorCode" => "UnverifiableSuperclassInstance"} ->
        :error

      %{"errorCode" => "VisibleQuantificationCheckFailureInType"} ->
        :error

      %{"errorCode" => "CannotApplyExpressionOfTypeOnType"} ->
        :error

      %{"errorCode" => "ErlangCompileError"} ->
        :error

      ###
      _ ->
        runtime_bug(
          logfile,
          {"###", "UNHANDLED_SUGGESTION_TAG",
           "please post this dump to the purerlex developers at https://github.com/Lesslie-Tech/purerlex/issues/new",
           x}
        )

        # An unknown error must still be shown, only an unknown warning can be dropped.
        if Map.get(x, :kind) == :error, do: :error, else: :warn_msg
    end
  end

  def runtime_bug(logfile, msg) do
    if logfile != nil do
      log("runtime_bug", msg, logfile)
    end

    IO.inspect(msg, width: :infinity, printable_limit: :infinity, limit: :infinity)
  end

  def apply_suggestion(
        %{
          "filename" => filename,
          "suggestion" => %{
            "replaceRange" => %{
              "startColumn" => start_column,
              "startLine" => start_line,
              "endColumn" => end_column,
              "endLine" => end_line
            },
            "replacement" => replacement
          }
        } = inp,
        state
      ) do
    # NOTE[drathier]: we're reading the file contents back for each applied fix, so they all get applied. We could do them all in-memory, but this is easier to do. It's way past midnight.

    case File.read(filename) do
      {:ok, old_content} ->
        reg =
          parse_out_span(%{
            :file_contents_before => old_content,
            :start_line => start_line,
            :start_column => start_column,
            :end_line => end_line,
            :end_column => end_column
          })

        # TODO[drathier]: why is there two trailing newlines in the suggested replacement?
        cleaned_replacement =
          replacement
          |> String.replace_suffix("\n\n", "\n")

        new_content =
          reg["prefix_lines"] <>
            reg["prefix_columns"] <>
            cleaned_replacement <>
            reg["suffix_columns"] <>
            reg["suffix_lines"]

        if new_content != old_content do
          log("apply_suggestion:applied", {inp}, state.logfile)

          case File.write(filename, new_content) do
            :ok ->
              nil

            {:error, err} ->
              runtime_bug(state.logfile, {"Failed to write file after auto-fix", filename, err})
          end

          :applied_suggestion
        else
          log("apply_suggestion:noop", {inp}, state.logfile)
          :no_change
        end

      {:error, err} ->
        runtime_bug(state.logfile, {"Failed to read file for auto-fix", filename, err})
        :error_reading_file
    end
  end

  defp await_task(t) do
    case Process.alive?(t) do
      true ->
        # IO.puts("Waiting for Erlang compilation to finish ...")
        ref = Process.monitor(t)
        receive do
          {:DOWN, ^ref, :process, ^t, :normal} -> :ok
        end
      false ->
        :ok
    end
  end

  defp await_tasks(state) do
    state.tasks
    |> Enum.map(fn t -> :ok = await_task(t) end)
    %{ state | tasks: [] }
  end

  defp print_elapsed(state) do
    ms = DateTime.diff(DateTime.utc_now(), state.started_at, :millisecond)
    IO.puts("Compilation took #{ms} ms")
  end

  defp reply(state, response) do
    {replying_to, waiting} = state.caller
    replying_to |> Enum.map(fn from -> GenServer.reply(from, response) end)
    %{state | caller: {waiting, []}}
  end

  defp trigger_additional_recompiles(state) do
    case state.caller do
      {[], _} -> nil
      {_waiting, _} -> trigger_recompile(:async)
    end
  end
end
