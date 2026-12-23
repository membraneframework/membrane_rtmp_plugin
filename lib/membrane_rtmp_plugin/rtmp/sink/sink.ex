defmodule Membrane.RTMP.Sink do
  @moduledoc """
  Membrane element being client-side of RTMP streams.
  It needs to receive at least one of: video stream in H264 format or audio in AAC format.
  Currently it supports only:
    - RTMP proper - "plain" RTMP protocol
    - RTMPS - RTMP over TLS/SSL
  other RTMP variants - RTMPT, RTMPE, RTMFP are not supported.
  Implementation based on FFmpeg.
  """
  use Membrane.Sink

  require Membrane.{H264, Logger}

  alias __MODULE__.Native
  alias Membrane.{AAC, Buffer, H264}

  @supported_protocols ["rtmp://", "rtmps://"]
  @connection_attempt_interval 500
  @type track_type :: :audio | :video

  defmodule ClosedByPeerError do
    @moduledoc """
    Raised by `Membrane.RTMP.Sink` when the remote side closes the connection during the stream.
    """
    defexception message: "the RTMP connection was closed by the remote side"
  end

  defmodule State do
    @moduledoc false

    alias Membrane.{Buffer, Pad}

    @enforce_keys [
      :rtmp_url,
      :max_attempts,
      :tracks,
      :reset_timestamps,
      :video_bitrate,
      :audio_bitrate,
      :on_closed_by_peer,
      :frame_buffer,
      :forward_mode?
    ]
    defstruct @enforce_keys ++
                [
                  attempts: 0,
                  native: nil,
                  ready?: false,
                  video_base_dts: nil,
                  closed_by_peer?: false
                ]

    @type t :: %__MODULE__{
            rtmp_url: String.t(),
            max_attempts: pos_integer() | :infinity,
            tracks: [Membrane.RTMP.Sink.track_type()],
            reset_timestamps: boolean(),
            video_bitrate: non_neg_integer(),
            audio_bitrate: non_neg_integer(),
            on_closed_by_peer: :raise | :notify,
            attempts: non_neg_integer(),
            native: reference() | nil,
            # Keys here are the pad names.
            frame_buffer: %{Pad.ref() => Buffer.t() | nil},
            ready?: boolean(),
            # Activated when one of the source inputs gets closed. Interleaving is
            # disabled, frame buffer is flushed and from that point buffers on the
            # remaining pad are simply forwarded to the output.
            # Always on if a single track is connected
            forward_mode?: boolean(),
            video_base_dts: Membrane.Time.t() | nil,
            closed_by_peer?: boolean()
          }
  end

  def_input_pad :audio,
    availability: :on_request,
    accepted_format: AAC,
    flow_control: :manual,
    demand_unit: :buffers

  def_input_pad :video,
    availability: :on_request,
    accepted_format: %H264{stream_structure: structure} when H264.is_avc(structure),
    flow_control: :manual,
    demand_unit: :buffers

  def_options rtmp_url: [
                spec: String.t(),
                description: """
                Destination URL of the stream. It needs to start with rtmp:// or rtmps:// depending on the protocol variant.
                This URL should be provided by your streaming service.
                """
              ],
              max_attempts: [
                spec: pos_integer() | :infinity,
                default: 1,
                description: """
                Maximum number of connection attempts before failing with an error.
                The attempts will happen every #{@connection_attempt_interval} ms
                """
              ],
              tracks: [
                spec: [track_type()],
                default: [:audio, :video],
                description: """
                A list of tracks, which will be sent. Can be `:audio`, `:video` or both.
                """
              ],
              reset_timestamps: [
                spec: boolean(),
                default: true,
                description: """
                If enabled, this feature adjusts the timing of outgoing FLV packets so that they begin from zero.
                Leaves it untouched otherwise.
                """
              ],
              video_bitrate: [
                spec: non_neg_integer(),
                default: 0,
                description: """
                Video bitrate in bits per second, advertised as `videodatarate` in the FLV metadata.
                `0` leaves it undeclared.
                """
              ],
              audio_bitrate: [
                spec: non_neg_integer(),
                default: 0,
                description: """
                Audio bitrate in bits per second, advertised as `audiodatarate` in the FLV metadata.
                `0` leaves it undeclared.
                """
              ],
              on_closed_by_peer: [
                spec: :raise | :notify,
                default: :raise,
                description: """
                What the sink does when the remote side closes the connection during the stream.
                `:raise` raises `Membrane.RTMP.Sink.ClosedByPeerError`.
                `:notify` sends `:closed_by_peer` to the parent and stops consuming the input.
                """
              ]

  @impl true
  def handle_init(_ctx, options) do
    unless String.starts_with?(options.rtmp_url, @supported_protocols) do
      raise ArgumentError, "Invalid destination URL provided"
    end

    unless options.max_attempts == :infinity or
             (is_integer(options.max_attempts) and options.max_attempts >= 1) do
      raise ArgumentError, "Invalid max_attempts option value: #{options.max_attempts}"
    end

    options = %{options | tracks: Enum.uniq(options.tracks)}

    if Enum.any?(options.tracks, &(&1 not in [:audio, :video])) do
      raise ArgumentError, "All track have to be either :audio or :video"
    end

    single_track? = length(options.tracks) == 1
    frame_buffer = Enum.map(options.tracks, &{Pad.ref(&1, 0), nil}) |> Enum.into(%{})

    state = %State{
      rtmp_url: options.rtmp_url,
      max_attempts: options.max_attempts,
      tracks: options.tracks,
      reset_timestamps: options.reset_timestamps,
      video_bitrate: options.video_bitrate,
      audio_bitrate: options.audio_bitrate,
      on_closed_by_peer: options.on_closed_by_peer,
      frame_buffer: frame_buffer,
      forward_mode?: single_track?
    }

    {[], state}
  end

  @impl true
  def handle_setup(_ctx, state) do
    audio? = :audio in state.tracks
    video? = :video in state.tracks

    {:ok, native} = Native.create(state.rtmp_url, audio?, video?)

    state = try_connect(%{state | native: native})
    {[], state}
  end

  @impl true
  def handle_playing(_ctx, state) do
    {build_demand(state), state}
  end

  @impl true
  def handle_pad_added(Pad.ref(_type, stream_id), _ctx, _state) when stream_id != 0,
    do: raise(ArgumentError, message: "Stream id must always be 0")

  @impl true
  def handle_pad_added(_pad, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_stream_format(
        Pad.ref(:video, 0),
        %H264{width: width, height: height, stream_structure: {_avc, dcr}},
        _ctx,
        state
      ) do
    case Native.init_video_stream(state.native, width, height, state.video_bitrate, dcr) do
      {:ok, ready?, native} ->
        Membrane.Logger.debug("Correctly initialized video stream.")
        {[], %{state | native: native, ready?: ready?}}

      {:error, :stream_format_resent} ->
        Membrane.Logger.warning(
          "Input stream format redefined on pad :video. RTMP Sink does not support dynamic stream parameters"
        )

        {[], state}

      {:error, reason} ->
        raise "initializing video stream failed with reason: #{inspect(reason)}"
    end
  end

  @impl true
  def handle_stream_format(Pad.ref(:audio, 0), %Membrane.AAC{} = stream_format, _ctx, state) do
    profile = AAC.profile_to_aot_id(stream_format.profile)
    sr_index = AAC.sample_rate_to_sampling_frequency_id(stream_format.sample_rate)
    channel_configuration = AAC.channels_to_channel_config_id(stream_format.channels)
    frame_length_id = AAC.samples_per_frame_to_frame_length_id(stream_format.samples_per_frame)

    aac_config =
      <<profile::5, sr_index::4, channel_configuration::4, frame_length_id::1, 0::1, 0::1>>

    case Native.init_audio_stream(
           state.native,
           stream_format.channels,
           stream_format.sample_rate,
           state.audio_bitrate,
           aac_config
         ) do
      {:ok, ready?, native} ->
        Membrane.Logger.debug("Correctly initialized audio stream.")
        {[], %{state | native: native, ready?: ready?}}

      {:error, :stream_format_resent} ->
        Membrane.Logger.warning(
          "Input stream format redefined on pad :audio. RTMP Sink does not support dynamic stream parameters"
        )

        {[], state}

      {:error, reason} ->
        raise "initializing audio stream failed with reason: #{inspect(reason)}"
    end
  end

  @impl true
  def handle_buffer(_pad, _buffer, _ctx, %{closed_by_peer?: true} = state) do
    {[], state}
  end

  def handle_buffer(pad, buffer, _ctx, %{ready?: false} = state) do
    {[], fill_frame_buffer(state, pad, buffer)}
  end

  def handle_buffer(pad, buffer, _ctx, %{forward_mode?: true} = state) do
    unless_closed_by_peer([demand: pad], write_frame(state, pad, buffer))
  end

  def handle_buffer(pad, buffer, _ctx, state) do
    state
    |> fill_frame_buffer(pad, buffer)
    |> write_frame_interleaved()
  end

  @impl true
  def handle_end_of_stream(_pad, _ctx, %{closed_by_peer?: true} = state) do
    {[], state}
  end

  def handle_end_of_stream(Pad.ref(type, 0), _ctx, state) do
    cond do
      state.forward_mode? ->
        case Native.finalize_stream(state.native) do
          :ok ->
            :ok

          {:error, reason} ->
            Membrane.Logger.warning("Finalizing stream failed: #{inspect(reason)}")
        end

        {[], state}

      state.ready? ->
        # The interleave logic does not work if either one of the inputs does not
        # produce buffers. From this point on we act as a "forward" filter.
        other_pad =
          case type do
            :audio -> :video
            :video -> :audio
          end
          |> then(&Pad.ref(&1, 0))

        state = flush_frame_buffer(state)
        unless_closed_by_peer([demand: other_pad], %{state | forward_mode?: true})

      true ->
        {[], state}
    end
  end

  defp try_connect(%{attempts: attempts, max_attempts: max_attempts} = state)
       when max_attempts != :infinity and attempts >= max_attempts do
    raise "failed to connect to '#{state.rtmp_url}' #{attempts} times, aborting"
  end

  defp try_connect(state) do
    state = %{state | attempts: state.attempts + 1}

    case Native.try_connect(state.native) do
      :ok ->
        Membrane.Logger.debug("Correctly initialized connection with: #{state.rtmp_url}")

        state

      {:error, error} when error in [:econnrefused, :etimedout] ->
        Membrane.Logger.warning(
          "Connection to #{state.rtmp_url} refused, retrying in #{@connection_attempt_interval}ms"
        )

        Process.sleep(@connection_attempt_interval)

        try_connect(state)

      {:error, reason} ->
        raise "failed to connect to '#{state.rtmp_url}': #{inspect(reason)}"
    end
  end

  defp build_demand(%{frame_buffer: frame_buffer}) do
    frame_buffer
    |> Enum.filter(fn {_pad, buffer} -> buffer == nil end)
    |> Enum.map(fn {pad, _buffer} -> {:demand, pad} end)
  end

  defp fill_frame_buffer(state, pad, buffer) do
    if state.frame_buffer[pad] == nil do
      put_frame(state, pad, buffer)
    else
      raise "attempted to overwrite frame buffer on pad #{inspect(pad)}"
    end
  end

  defp write_frame_interleaved(
         %{
           frame_buffer: %{Pad.ref(:audio, 0) => audio, Pad.ref(:video, 0) => video}
         } = state
       )
       when audio == nil or video == nil do
    # We still have to wait for the other frame.
    {[], state}
  end

  defp write_frame_interleaved(%{frame_buffer: frame_buffer} = state) do
    {pad, buffer} =
      Enum.min_by(frame_buffer, fn {_pad, buffer} ->
        buffer
        |> Buffer.get_dts_or_pts()
        |> Ratio.ceil()
      end)

    state =
      state
      |> write_frame(pad, buffer)
      |> put_frame(pad, nil)

    unless_closed_by_peer(build_demand(state), state)
  end

  defp flush_frame_buffer(%{frame_buffer: frame_buffer} = state) do
    pads_with_buffer =
      frame_buffer
      |> Enum.filter(fn {_pad, buffer} -> buffer != nil end)
      |> Enum.sort(fn {_left_pad, left}, {_right_pad, right} ->
        Buffer.get_dts_or_pts(left) <= Buffer.get_dts_or_pts(right)
      end)

    Enum.reduce(pads_with_buffer, state, fn {pad, buffer}, state ->
      state
      |> write_frame(pad, buffer)
      |> put_frame(pad, nil)
    end)
  end

  defp put_frame(state, pad, buffer) do
    %{state | frame_buffer: Map.put(state.frame_buffer, pad, buffer)}
  end

  defp write_frame(state, Pad.ref(:audio, 0), buffer) do
    buffer_pts = Ratio.ceil(buffer.pts)

    case Native.write_audio_frame(state.native, buffer.payload, buffer_pts) do
      {:ok, native} ->
        %{state | native: native}

      {:error, :closed_by_peer} ->
        closed_by_peer(state)

      {:error, reason} ->
        raise "writing audio frame failed with reason: #{inspect(reason)}"
    end
  end

  defp write_frame(state, Pad.ref(:video, 0), buffer) do
    {{dts, pts}, state} = buffer_timings(buffer, state)

    case Native.write_video_frame(
           state.native,
           buffer.payload,
           dts,
           pts,
           buffer.metadata.h264.key_frame?
         ) do
      {:ok, native} ->
        %{state | native: native}

      {:error, :closed_by_peer} ->
        closed_by_peer(state)

      {:error, reason} ->
        raise "writing video frame failed with reason: #{inspect(reason)}"
    end
  end

  defp closed_by_peer(state) do
    # The remote side may have closed only its sending direction, so we still end the publish and close ours.
    Native.finalize_stream(state.native)

    if state.on_closed_by_peer == :raise do
      raise ClosedByPeerError
    end

    %{state | closed_by_peer?: true}
  end

  defp unless_closed_by_peer(_actions, %{closed_by_peer?: true} = state) do
    {[notify_parent: :closed_by_peer], state}
  end

  defp unless_closed_by_peer(actions, state) do
    {actions, state}
  end

  defp buffer_timings(buffer, state) do
    dts = buffer.dts || buffer.pts
    pts = buffer.pts || buffer.dts
    correct_timings(dts, pts, state)
  end

  defp correct_timings(dts, pts, %{reset_timestamps: false} = state) do
    {{dts, pts}, state}
  end

  defp correct_timings(dts, pts, state) do
    base_dts = state.video_base_dts || dts
    {{dts - base_dts, pts - base_dts}, %{state | video_base_dts: base_dts}}
  end
end
