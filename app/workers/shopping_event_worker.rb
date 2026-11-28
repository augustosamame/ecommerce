# Delivers one WhatsApp shopper event to the CRM (see
# Ecommerce::Shopping::Events). Retried by Sidekiq with backoff; the CRM
# dedups by event_id, so a retry after a timeout is harmless.
class ShoppingEventWorker
  include Sidekiq::Worker
  sidekiq_options retry: 12

  def perform(body)
    url = Ecommerce::Control.get_control_value("shopping_crm_webhook_url").to_s
    return if url.blank?

    response = HTTParty.post(url, body: body, timeout: 15, headers: {
      "Content-Type" => "application/json",
      "X-Shopping-Signature" => Ecommerce::Shopping::Events.sign(body)
    })
    return if response.success?
    raise "CRM shopping webhook #{response.code}: #{response.body.to_s.first(200)}"
  end
end
