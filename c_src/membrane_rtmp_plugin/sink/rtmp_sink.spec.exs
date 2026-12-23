module Membrane.RTMP.Sink.Native

state_type "State"
interface [NIF]

spec create(rtmp_url :: string, audio_present :: bool, video_present :: bool) ::
       {:ok :: label, state} | {:error :: label, :alloc_failed :: label}

# WARN: connect will conflict with POSIX function name
spec try_connect(state) ::
       (:ok :: label)
       | {:error :: label, :econnrefused :: label}
       | {:error :: label, :etimedout :: label}
       | {:error :: label, :closed_by_us :: label}
       | {:error :: label, reason :: string}

spec finalize_stream(state) ::
       (:ok :: label) | {:error :: label, :write_trailer_failed :: label}

spec init_video_stream(
       state,
       width :: int,
       height :: int,
       bitrate :: int64,
       avc_config :: payload
     ) ::
       {:ok :: label, ready :: bool, state}
       | {:error :: label, :stream_format_resent :: label}
       | {:error :: label, :closed_by_us :: label}
       | {:error :: label, :not_connected :: label}

spec write_video_frame(state, frame :: payload, dts :: int64, pts :: int64, is_key_frame :: bool) ::
       {:ok :: label, state}
       | {:error :: label, :closed_by_us :: label}
       | {:error :: label, :not_initialized :: label}
       | {:error :: label, :not_ready :: label}
       | {:error :: label, :closed_by_peer :: label}
       | {:error :: label, reason :: string}

spec init_audio_stream(
       state,
       channels :: int,
       sample_rate :: int,
       bitrate :: int64,
       aac_config :: payload
     ) ::
       {:ok :: label, ready :: bool, state}
       | {:error :: label, :stream_format_resent :: label}
       | {:error :: label, :closed_by_us :: label}
       | {:error :: label, :not_connected :: label}

spec write_audio_frame(state, frame :: payload, pts :: int64) ::
       {:ok :: label, state}
       | {:error :: label, :closed_by_us :: label}
       | {:error :: label, :not_initialized :: label}
       | {:error :: label, :not_ready :: label}
       | {:error :: label, :closed_by_peer :: label}
       | {:error :: label, reason :: string}

dirty :io, write_video_frame: 5, write_audio_frame: 3, try_connect: 1, finalize_stream: 1
