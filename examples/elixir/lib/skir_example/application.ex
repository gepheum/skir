defmodule SkirExample.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [{SkirExample.Store, name: SkirExample.Store}]

    children =
      if Application.fetch_env!(:skir_elixir_example, :serve) do
        children ++
          [
            {Bandit,
             plug: SkirExample.Router,
             ip: {127, 0, 0, 1},
             port: Application.fetch_env!(:skir_elixir_example, :port)}
          ]
      else
        children
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: SkirExample.Supervisor)
  end
end
