class SendUnpaidToPaidInteraktWorker
  include Sidekiq::Worker

  def perform(order_id)
    order = Ecommerce::Order.find(order_id)
    return if order.stage == 'stage_void' || order.status == 'void'
    if order.payment_status == 'unpaid'
      user = order.user
      if Ecommerce::Shopping::Events.notices_via_crm?
        return Ecommerce::Shopping::Events.emit_notice("notice.order_unpaid", user: user, order: order)
      end
      Interakt.new.send_message({
        user_id: order.user.id,
        template: "unpaid_order_reminder_v2",
        language_code: "es",
        header_values: [],
        body_values: [order.user.name, order.id, "#{order.currency} #{order.amount.to_s}", order.friendly_shipping_address, "1"],
        button_values: {"0": ["#{order.id}"]}
      })
    end
  end
end
