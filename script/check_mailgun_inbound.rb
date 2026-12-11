# Check of the Mailgun inbound endpoint (v2.7.0) against the running core:
# unsigned, bad signature, signed 8-bit mail, job arguments, replay, stale
# timestamp. Run it with rails runner exactly like validate_live.rb (same
# PLUGIN_RB, same /tmp/plugin_new copy) after a change to the controller or a
# core upgrade. Nothing is enqueued (Jobs.enqueue is stubbed in this process),
# mailgun_api_key is stubbed in this process only, one Redis replay key is set
# and deleted again. Exit 0 = INBOUND OK.
$stdout.sync = true
src = File.read(ENV.fetch("PLUGIN_RB", "/tmp/plugin_new/plugin.rb"))
code = src[/^  class ::RumxMailgunInboundController.*?^  end\n/m] or (puts("INBOUND FAIL: controller block not found"); exit!(1))
eval(code, TOPLEVEL_BINDING, "plugin.rb")

key = "check-#{SecureRandom.hex(16)}" # stub signing key, this process only
SiteSetting.define_singleton_method(:mailgun_api_key) { key }
$captured = []
Jobs.singleton_class.prepend(Module.new { define_method(:enqueue) { |name, args = {}| $captured << [name, args]; nil } })

def call(params)
  env = Rack::MockRequest.env_for("/rumx/mailgun/inbound-mime", method: "POST", params: params)
  # what the router sets; param_encoding looks the controller up from here
  env["action_dispatch.request.path_parameters"] = { controller: "rumx_mailgun_inbound", action: "create" }
  RumxMailgunInboundController.action(:create).call(env).first
rescue => e
  "#{e.class}: #{e.message.lines.first.to_s.strip[0, 100]}"
end

sign = ->(ts, tok) { OpenSSL::HMAC.hexdigest("SHA256", key, "#{ts}#{tok}") }
ts = Time.now.to_i.to_s
token = SecureRandom.hex(25)
mime = "From: a@example.com\r\nTo: reply+x@example.com\r\nSubject: T\r\n\r\nH\xE4llo\r\n".b
fails = []

s = call({})
fails << "unsigned -> #{s}" unless s == 406
s = call("timestamp" => ts, "token" => token, "signature" => "0" * 64, "body-mime" => mime)
fails << "bad signature -> #{s}" unless s == 406
s = call("timestamp" => ts, "token" => token, "signature" => sign.(ts, token), "body-mime" => mime)
fails << "signed 8-bit mail -> #{s}" unless s == 200
job = $captured.first
unless $captured.size == 1 && job[0] == :process_email && job[1][:source] == "handle_mail" &&
         job[1][:retry_on_rate_limit] == true && job[1][:mail].valid_encoding? && job[1][:mail].include?("Hällo")
  fails << "enqueue -> #{$captured.inspect[0, 200]}"
end
s = call("timestamp" => ts, "token" => token, "signature" => sign.(ts, token), "body-mime" => mime)
fails << "replay -> #{s}" unless s == 406
old = (Time.now.to_i - 13 * 3600).to_s
t2 = SecureRandom.hex(25)
s = call("timestamp" => old, "token" => t2, "signature" => sign.(old, t2), "body-mime" => mime)
fails << "13h old -> #{s}" unless s == 406
fails << "extra enqueue -> #{$captured.size}" unless $captured.size == 1

Discourse.redis.del("rumx_mailgun_inbound_#{token}")
puts(fails.empty? ? "INBOUND OK (unsigned, bad signature, signed 8-bit, job args, replay, old timestamp)" : "INBOUND FAIL:\n  " + fails.join("\n  "))
exit!(fails.empty? ? 0 : 1)
