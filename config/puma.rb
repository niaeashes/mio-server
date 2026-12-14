# Bind to localhost by default: tailscale serve is then the sole way in, with
# https at the address auth.origin names. HOST (e.g. the Tailscale IP) listens
# there directly instead; the API still needs a signed-in family member, but
# passkeys work only on pages opened from auth.origin.
bind "tcp://#{ENV.fetch("HOST", "127.0.0.1")}:#{ENV.fetch("PORT", "4567")}"
# Each open SSE connection holds a thread.
threads 4, 32
workers 0 # single process: the inference queue and the SSE hub live in memory
# SSE responses never finish on their own, so a graceful stop would wait for
# them forever. Puma has no hook for "shutdown started", so after boot (when
# Puma has installed its own handlers) we put a step in front of INT/TERM that
# tells the SSE streams to end. Clients reconnect by themselves.
after_booted do
  %w[INT TERM].each do |sig|
    previous = Signal.trap(sig) do
      Mio::SSEBody.stopping = true
      previous.call if previous.respond_to?(:call)
    end
  end
end
# Backstop for anything else that hangs.
force_shutdown_after 3
