defmodule Membrane.RTMP.SinkTest do
  use ExUnit.Case, async: true
  import Membrane.Testing.Assertions

  require Logger

  require Membrane.Pad

  alias Membrane.Pad
  alias Membrane.Testing.Pipeline

  @input_video_url "https://raw.githubusercontent.com/membraneframework/static/gh-pages/samples/big-buck-bunny/bun33s_480x270.h264"
  @input_audio_url "https://raw.githubusercontent.com/membraneframework/static/gh-pages/samples/big-buck-bunny/bun33s.aac"

  @rtmp_server_url "rtmp://localhost:49500/app/sink_test"
  @reference_flv_path "test/fixtures/bun33s.flv"
  @reference_flv_audio_path "test/fixtures/bun33s_audio.flv"
  @reference_flv_video_path "test/fixtures/bun33s_video.flv"

  setup ctx do
    flv_output_file = Path.join(ctx.tmp_dir, "rtmp_sink_test.flv")
    %{flv_output_file: flv_output_file}
  end

  @tag :tmp_dir
  test "Checks if audio and video are interleaved correctly", %{tmp_dir: tmp_dir} do
    output_file = Path.join(tmp_dir, "rtmp_sink_interleave_test.flv")

    rtmp_server = Task.async(fn -> start_rtmp_server(output_file) end)
    sink_pipeline_pid = start_interleaving_sink_pipeline(@rtmp_server_url)

    # There's an RC - there's no way to ensure RTMP server starts to listen before pipeline is started
    # so it may retry a few times before succeeding

    assert_start_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(:video, 0), 5_000)
    assert_start_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(:audio, 0))

    assert_end_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(:video, 0), 5_000)
    assert_end_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(:audio, 0))

    :ok = Pipeline.terminate(sink_pipeline_pid)
    # RTMP server should terminate when the connection is closed
    assert :ok = Task.await(rtmp_server)

    assert File.exists?(output_file)
  end

  @tag :tmp_dir
  test "Check if audio and video streams are correctly received by RTMP server instance", %{
    flv_output_file: flv_output_file
  } do
    test_stream_correctly_received(flv_output_file, @reference_flv_path, [:audio, :video])
  end

  @tag :tmp_dir
  test "Check if a single audio track is correctly received by RTMP server instance", %{
    flv_output_file: flv_output_file
  } do
    test_stream_correctly_received(flv_output_file, @reference_flv_audio_path, [:audio])
  end

  @tag :tmp_dir
  test "Check if a single video track is correctly received by RTMP server instance", %{
    flv_output_file: flv_output_file
  } do
    test_stream_correctly_received(flv_output_file, @reference_flv_video_path, [:video])
  end

  @tag :tmp_dir
  test "Declares the configured bitrates in the FLV metadata", %{
    flv_output_file: flv_output_file
  } do
    rtmp_server = Task.async(fn -> start_rtmp_server(flv_output_file) end)

    sink_pipeline_pid =
      start_sink_pipeline(@rtmp_server_url, [:audio, :video],
        video_bitrate: 4_500_000,
        audio_bitrate: 128_000
      )

    assert_end_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(:video, 0), 5_000)
    assert_end_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(:audio, 0))
    :ok = Pipeline.terminate(sink_pipeline_pid)
    assert :ok = Task.await(rtmp_server)

    flv = File.read!(flv_output_file)
    assert amf_number(flv, "videodatarate") == 4_500_000 / 1024
    assert amf_number(flv, "audiodatarate") == 128_000 / 1024
  end

  @tag :tmp_dir
  test "Raises when the server closes the connection" do
    handle_new_client = fn client_ref, _app, _stream_key ->
      Membrane.RTMPServer.ClientHandler.demand_data(client_ref, 1)

      # Killing the socket owner a moment after the publish drops the connection mid-stream.
      spawn(fn ->
        Process.sleep(300)
        Process.exit(client_ref, :kill)
      end)

      Membrane.RTMP.Source.ClientHandlerImpl
    end

    handle_new_client
    |> start_sink_pipeline_with_server()
    |> assert_closed_by_peer()
  end

  @tag :tmp_dir
  test "Drops buffers and notifies the parent when the server closes the connection" do
    handle_new_client = fn client_ref, _app, _stream_key ->
      Membrane.RTMPServer.ClientHandler.demand_data(client_ref, 1)

      spawn(fn ->
        Process.sleep(300)
        Process.exit(client_ref, :kill)
      end)

      Membrane.RTMP.Source.ClientHandlerImpl
    end

    {:ok, server} = Membrane.RTMPServer.start_link(port: 0, handle_new_client: handle_new_client)
    rtmp_url = "rtmp://localhost:#{Membrane.RTMPServer.get_port(server)}/app/key"

    pipeline =
      start_sink_pipeline(rtmp_url, [:audio, :video], on_connection_closed: :drop_buffers)

    assert_pipeline_notified(pipeline, :rtmp_sink, :connection_closed, 5_000)
    assert_end_of_stream(pipeline, :rtmp_sink, Pad.ref(:video, 0), 5_000)
    assert_end_of_stream(pipeline, :rtmp_sink, Pad.ref(:audio, 0), 5_000)
    refute_pipeline_notified(pipeline, :rtmp_sink, :connection_closed, 0)
  end

  defmodule ReportingClientHandler do
    @behaviour Membrane.RTMPServer.ClientHandler

    @impl true
    def handle_init(test_pid) do
      test_pid
    end

    @impl true
    def handle_data_available(_payload, test_pid) do
      test_pid
    end

    @impl true
    def handle_delete_stream(test_pid) do
      send(test_pid, :delete_stream)
      test_pid
    end

    @impl true
    def handle_connection_closed(test_pid) do
      send(test_pid, :connection_closed)
      test_pid
    end

    @impl true
    def handle_info(_message, test_pid) do
      test_pid
    end
  end

  @tag :tmp_dir
  test "Ends the publish when the server only stops sending" do
    test_pid = self()

    handle_new_client = fn client_ref, _app, _stream_key ->
      Membrane.RTMPServer.ClientHandler.demand_data(client_ref, 1_000_000)

      spawn(fn ->
        Process.sleep(300)
        :gen_tcp.shutdown(:sys.get_state(client_ref).socket, :write)
      end)

      {ReportingClientHandler, test_pid}
    end

    handle_new_client
    |> start_sink_pipeline_with_server()
    |> assert_closed_by_peer()

    assert_receive :delete_stream, 2_000
    assert_receive :connection_closed, 2_000
  end

  @tag :tmp_dir
  test "Ends the publish when dropping buffers after the server stops sending" do
    test_pid = self()

    handle_new_client = fn client_ref, _app, _stream_key ->
      Membrane.RTMPServer.ClientHandler.demand_data(client_ref, 1_000_000)

      spawn(fn ->
        Process.sleep(300)
        :gen_tcp.shutdown(:sys.get_state(client_ref).socket, :write)
      end)

      {ReportingClientHandler, test_pid}
    end

    resend_stream_format = :atomics.new(1, [])
    sink_opts = [on_connection_closed: :drop_buffers]

    pipeline =
      start_sink_pipeline_with_server(handle_new_client, sink_opts, resend_stream_format)

    assert_pipeline_notified(pipeline, :rtmp_sink, :connection_closed, 5_000)
    assert_receive :delete_stream, 2_000
    assert_receive :connection_closed, 2_000

    ref = Process.monitor(pipeline)
    :atomics.put(resend_stream_format, 1, 1)
    refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 500
  end

  defp assert_closed_by_peer(pipeline) do
    ref = Process.monitor(pipeline)

    assert_receive {:DOWN, ^ref, :process, _pid,
                    {:membrane_child_crash, :rtmp_sink,
                     {%Membrane.RTMP.Sink.ClosedByPeerError{}, _stacktrace}}},
                   5_000
  end

  defp start_sink_pipeline_with_server(
         handle_new_client,
         sink_opts \\ [],
         resend_stream_format \\ :atomics.new(1, [])
       ) do
    import Membrane.ChildrenSpec

    {:ok, server} = Membrane.RTMPServer.start_link(port: 0, handle_new_client: handle_new_client)

    rtmp_url = "rtmp://localhost:#{Membrane.RTMPServer.get_port(server)}/app/key"

    stream_format = %Membrane.AAC{
      profile: :LC,
      sample_rate: 44_100,
      channels: 2,
      samples_per_frame: 1024
    }

    generator = fn pts, size ->
      buffers =
        Enum.map(0..(size - 1), fn i ->
          %Membrane.Buffer{payload: <<0::8000>>, pts: Membrane.Time.milliseconds(pts + i)}
        end)

      format_actions =
        if :atomics.get(resend_stream_format, 1) == 1,
          do: [stream_format: {:output, stream_format}],
          else: []

      {format_actions ++ [buffer: {:output, buffers}], pts + size}
    end

    source = %Membrane.Testing.Source{output: {0, generator}, stream_format: stream_format}

    spec =
      child(:source, source)
      |> via_in(Pad.ref(:audio, 0))
      |> child(
        :rtmp_sink,
        struct!(Membrane.RTMP.Sink, [rtmp_url: rtmp_url, tracks: [:audio]] ++ sink_opts)
      )

    Pipeline.start_supervised!(spec: spec, test_process: self())
  end

  defp amf_number(flv, key) do
    {pos, len} = :binary.match(flv, key)
    <<0, value::float-64-big>> = binary_part(flv, pos + len, 9)
    value
  end

  defp test_stream_correctly_received(flv_output, fixture, tracks) do
    rtmp_server = Task.async(fn -> start_rtmp_server(flv_output) end)

    sink_pipeline_pid = start_sink_pipeline(@rtmp_server_url, tracks)

    # There's an RC - there's no way to ensure RTMP server starts to listen before pipeline is started
    # so it may retry a few times before succeeding

    Enum.each(
      tracks,
      &assert_start_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(^&1, 0), 5_000)
    )

    Enum.each(
      tracks,
      &assert_end_of_stream(sink_pipeline_pid, :rtmp_sink, Pad.ref(^&1, 0), 5_000)
    )

    :ok = Pipeline.terminate(sink_pipeline_pid)
    # RTMP server should terminate when the connection is closed
    assert :ok = Task.await(rtmp_server)

    assert File.exists?(flv_output)
    assert File.stat!(flv_output).size == File.stat!(fixture).size
  end

  defp start_interleaving_sink_pipeline(rtmp_url) do
    import Membrane.ChildrenSpec

    options = [
      spec: [
        child(:rtmp_sink, %Membrane.RTMP.Sink{rtmp_url: rtmp_url, max_attempts: 5}),
        #
        child(:video_source, %Membrane.File.Source{location: "test/fixtures/video.msr"})
        |> child(:video_deserializer, Membrane.Stream.Deserializer)
        |> child(:video_payloader, %Membrane.H264.Parser{
          output_stream_structure: :avc1
        })
        |> via_in(Pad.ref(:video, 0))
        |> get_child(:rtmp_sink),
        #
        child(:audio_source, %Membrane.File.Source{location: "test/fixtures/audio.msr"})
        |> child(:audio_deserializer, Membrane.Stream.Deserializer)
        |> child(:audio_parser, Membrane.AAC.Parser)
        |> via_in(Pad.ref(:audio, 0))
        |> get_child(:rtmp_sink)
      ],
      test_process: self()
    ]

    Pipeline.start_link_supervised!(options)
  end

  defp start_sink_pipeline(rtmp_url, tracks, sink_opts \\ []) do
    import Membrane.ChildrenSpec

    options = [
      spec:
        [
          child(
            :rtmp_sink,
            struct!(
              Membrane.RTMP.Sink,
              [rtmp_url: rtmp_url, tracks: tracks, max_attempts: 5] ++ sink_opts
            )
          )
        ] ++
          get_audio_elements(tracks) ++
          get_video_elements(tracks),
      test_process: self()
    ]

    Pipeline.start_link_supervised!(options)
  end

  defp get_audio_elements(tracks) do
    import Membrane.ChildrenSpec

    if :audio in tracks do
      [
        child(:audio_source, %Membrane.Hackney.Source{
          location: @input_audio_url,
          hackney_opts: [follow_redirect: true]
        })
        |> child(:audio_parser, %Membrane.AAC.Parser{
          out_encapsulation: :none
        })
        |> via_in(Pad.ref(:audio, 0))
        |> get_child(:rtmp_sink)
      ]
    else
      []
    end
  end

  defp get_video_elements(tracks) do
    import Membrane.ChildrenSpec

    if :video in tracks do
      [
        child(:video_source, %Membrane.Hackney.Source{
          location: @input_video_url,
          hackney_opts: [follow_redirect: true]
        })
        |> child(:video_parser, %Membrane.H264.Parser{
          output_stream_structure: :avc1,
          generate_best_effort_timestamps: %{framerate: {30, 1}}
        })
        |> via_in(Pad.ref(:video, 0))
        |> get_child(:rtmp_sink)
      ]
    else
      []
    end
  end

  @spec start_rtmp_server(Path.t()) :: :ok | :error
  def start_rtmp_server(out_file) do
    import FFmpex
    use FFmpex.Options

    command =
      FFmpex.new_command()
      |> add_global_option(%FFmpex.Option{
        name: "-listen",
        argument: "1",
        require_arg: true,
        contexts: [:global]
      })
      |> add_input_file(@rtmp_server_url)
      |> add_file_option(option_f("flv"))
      |> add_output_file(out_file)
      |> add_file_option(option_c("copy"))

    case FFmpex.execute(command) do
      {:ok, _stdout} ->
        :ok

      {:error, {error, exit_code}} ->
        Logger.error(
          """
          FFmpeg exited with a non-zero exit code (#{exit_code}) and the error message:
          #{error}
          """
          |> String.trim()
        )

        :error
    end
  end
end
