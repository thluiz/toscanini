defmodule ToscaniniWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :toscanini

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
  plug Plug.Parsers,
    # 12 MB: photo of a book page (POST /publish/book-photo). The nginx route has
    # the same limit.
    parsers: [:urlencoded, {:multipart, length: 12_000_000}, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug ToscaniniWeb.Router
end
