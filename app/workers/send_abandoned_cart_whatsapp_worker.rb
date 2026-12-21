# The WhatsApp counterpart of the abandoned-cart email: with the
# whatsapp_notices_via_crm Control on, the CRM sends it from the shopper
# number with an approved template listing the cart's items (and the same
# one-time coupon as the email), so a reply reaches the shopper bot.
class SendAbandonedCartWhatsappWorker
  include Sidekiq::Worker

  ITEMS_MAX = 10

  def perform(cart_id, coupon_id = nil)
    return unless Ecommerce::Shopping::Events.notices_via_crm?
    cart = Ecommerce::Cart.find_by(id: cart_id)
    return if cart.nil? || cart.user.nil? || cart.status != "active"

    items = Globalize.with_locale(:"es-PE") do
      cart.cart_items.includes(:product).first(ITEMS_MAX).filter_map do |item|
        name = item.product&.name.presence || Globalize.with_locale(:"en-PE") { item.product&.name }
        { name: name.to_s.squish, quantity: item.quantity.to_i } if name.present? && item.quantity.to_i.positive?
      end
    end
    return if items.empty?

    data = { cart_id: cart.id, items: items }
    coupon = coupon_id && Ecommerce::Control.find_by(name: "send_abandoned_cart_coupon")&.boolean_value &&
             Ecommerce::Coupon.find_by(id: coupon_id)
    if coupon
      data[:coupon_code] = coupon.coupon_code
      data[:discount] = "#{coupon.discount_percentage_decimal.to_f.to_s.sub(/\.0\z/, '')}%"
    end
    Ecommerce::Shopping::Events.emit_notice("notice.abandoned_cart", user: cart.user, data: data)
  end
end
