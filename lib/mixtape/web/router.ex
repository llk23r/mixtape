defmodule Mixtape.Web.Router do
  @moduledoc "Root HTTP router — framework API at /api, app routes via config."
  use Plug.Router

  plug Corsica, origins: "*", allow_headers: :all, allow_methods: :all
  plug :match
  plug :dispatch

  forward "/api", to: Mixtape.Web.ApiRouter

  match _ do
    case Application.get_env(:mixtape, :web, [])[:app_router] do
      nil ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(404, Jason.encode!(%{error: "not found"}))

      router ->
        router.call(conn, router.init([]))
    end
  end
end
