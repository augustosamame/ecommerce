# WhatsApp personal shopper (see docs/whatsapp-shopper-plan.md in the host).
#
# - carts.coupon_code: the coupon the customer applied in the chat. WhatsApp
#   carts are owned through device_id "wa:<e164>" (never user_id), so the web
#   and app cart lookups by user_id never pick them up.
# - coupons.whatsapp_enabled: per-platform switch like web_enabled/app_enabled,
#   back-filled from web_enabled so today's web coupons also work in the chat.
# - orders.delivery_date / delivery_window: the window the customer picked.
# - ecommerce_pay_links: single-use payment links sent in the chat.
# - Controls for delivery windows and pay links.
class AddWhatsappShopping < ActiveRecord::Migration[7.0]
  CONTROLS = {
    "shopping_delivery_windows"      => ["WhatsApp shopper: delivery windows (key|label, comma separated)", "text", "09-13|9 am – 1 pm,14-18|2 – 6 pm"],
    "shopping_delivery_cutoff_hour"  => ["WhatsApp shopper: same-day cutoff hour (Lima, 0-23)", "integer", 11],
    "shopping_delivery_closed_weekdays" => ["WhatsApp shopper: weekdays without delivery (0=Sun … 6=Sat, comma separated)", "text", ""],
    "shopping_delivery_days_ahead"   => ["WhatsApp shopper: days of delivery options to offer", "integer", 4],
    "shopping_pay_link_ttl_minutes"  => ["WhatsApp shopper: pay link lifetime in minutes", "integer", 120],
    "shopping_whatsapp_number"       => ["WhatsApp shopper: WhatsApp number in E.164 without + (for back-to-chat links)", "text", ""],
    "shopping_crm_webhook_url"       => ["WhatsApp shopper: CRM webhook URL for order events", "text", ""]
  }.freeze

  def up
    add_column :ecommerce_carts, :coupon_code, :string

    add_column :ecommerce_coupons, :whatsapp_enabled, :boolean, default: false, null: false
    execute "UPDATE ecommerce_coupons SET whatsapp_enabled = COALESCE(web_enabled, false)"

    add_column :ecommerce_orders, :delivery_date, :date
    add_column :ecommerce_orders, :delivery_window, :string

    create_table :ecommerce_pay_links do |t|
      t.string   :token_digest, null: false
      t.bigint   :user_id, null: false
      t.bigint   :cart_id, null: false
      t.bigint   :order_id
      t.bigint   :address_id, null: false
      t.jsonb    :quote, null: false, default: {}
      t.integer  :amount_usd_cents, null: false
      t.integer  :amount_pen_cents, null: false
      t.string   :coupon_code
      t.integer  :efact_type, null: false, default: 0
      t.string   :required_doc
      t.date     :delivery_date
      t.string   :delivery_window
      t.string   :delivery_comments
      t.string   :crm_ref
      t.string   :locale, null: false, default: "es-PE"
      t.integer  :status, null: false, default: 0
      t.datetime :expires_at, null: false
      t.datetime :paid_at
      t.timestamps
    end
    add_index :ecommerce_pay_links, :token_digest, unique: true
    add_index :ecommerce_pay_links, [:status, :expires_at]
    add_index :ecommerce_pay_links, :cart_id
    add_index :ecommerce_pay_links, :order_id

    CONTROLS.each do |name, (label, type, value)|
      next if Ecommerce::Control.where(name: name).exists?
      attrs = { name: name, localized_name: label, value_field_type: type }
      attrs[type == "integer" ? :integer_value : :text_value] = value
      Ecommerce::Control.create!(attrs)
    end
  end

  def down
    Ecommerce::Control.where(name: CONTROLS.keys).delete_all
    drop_table :ecommerce_pay_links
    remove_column :ecommerce_orders, :delivery_window
    remove_column :ecommerce_orders, :delivery_date
    remove_column :ecommerce_coupons, :whatsapp_enabled
    remove_column :ecommerce_carts, :coupon_code
  end
end
