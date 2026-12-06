module Ecommerce
  # A customer's WhatsApp number and their restock-reminder consent. The
  # shopper asks once, after a paid order with restockable products; the
  # answer can be changed any time from the chat ("Stop reminders").
  class WhatsappContact < ApplicationRecord
    self.table_name = "ecommerce_whatsapp_contacts"

    # At most one proactive restock message per customer in this window.
    RESTOCK_INTERVAL = 7.days

    belongs_to :user

    validates :phone, format: { with: /\A\d{8,15}\z/ }

    def self.record_restock_answer!(user:, phone:, opt_in:)
      contact = find_or_initialize_by(user_id: user.id)
      contact.update!(phone: phone, restock_opt_in: opt_in, restock_opted_at: Time.current)
      contact
    end

    def restock_allowed_now?
      restock_opt_in == true && (restock_last_sent_at.nil? || restock_last_sent_at < RESTOCK_INTERVAL.ago)
    end
  end
end
