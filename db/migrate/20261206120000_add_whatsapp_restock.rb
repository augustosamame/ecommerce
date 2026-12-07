# WhatsApp restock reminders.
# - ecommerce_whatsapp_contacts: the customer's answer to "want a reminder
#   here when you're running low?", asked after a paid WhatsApp order, and the
#   number they use. restock_opt_in is null until they answer.
# - ecommerce_restock_reminders.whatsapp_sent_at: reminders already covered by
#   a WhatsApp message (one message can cover several products).
class AddWhatsappRestock < ActiveRecord::Migration[7.0]
  def change
    create_table :ecommerce_whatsapp_contacts do |t|
      t.bigint   :user_id, null: false
      t.string   :phone, null: false
      t.boolean  :restock_opt_in
      t.datetime :restock_opted_at
      t.datetime :restock_last_sent_at
      t.timestamps
    end
    add_index :ecommerce_whatsapp_contacts, :user_id, unique: true

    add_column :ecommerce_restock_reminders, :whatsapp_sent_at, :datetime
  end
end
