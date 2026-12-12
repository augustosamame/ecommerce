class SendBackInStockWorker
  include Sidekiq::Worker

  def perform(product_name, product_id, user_id)
    if Ecommerce::Shopping::Events.notices_via_crm?
      user = User.find_by(id: user_id)
      return unless user
      return Ecommerce::Shopping::Events.emit_notice("notice.back_in_stock", user: user,
                                                     data: { product_id: product_id, product_name: product_name })
    end
    Interakt.new.send_message({
      user_id: user_id,
      template: "back_in_stock_alert_v2",
      language_code: "es",
      header_values: [],
      body_values: [product_name],
      button_values: {"0": [product_id]}
    })
  end
end
