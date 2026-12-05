defmodule SkirExample.Router do
  @moduledoc "Small Plug HTTP boundary; Skir's runtime owns the RPC wire protocol."
  use Plug.Router

  def init(opts), do: opts

  plug(:put_store)
  plug(:match)
  plug(:dispatch)

  get "/" do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, "<h1>Skir Elixir example</h1><a href='/myapi?studio'>Open Skir Studio</a>")
  end

  get "/health" do
    send_resp(conn, 200, "OK")
  end

  match "/myapi" do
    Skir.RPC.Plug.call(conn, service: SkirExample.RPC.service(conn.assigns.store))
  end

  match _ do
    send_resp(conn, 404, "Not found")
  end

  defp put_store(conn, opts),
    do: assign(conn, :store, Keyword.get(opts, :store, SkirExample.Store))
end
