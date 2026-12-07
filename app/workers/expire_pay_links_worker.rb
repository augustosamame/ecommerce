# Marks WhatsApp pay links past their expiry and tells the CRM, so the bot
# can offer a new link. Scheduled every 5 minutes (config/schedule.rb).
class ExpirePayLinksWorker
  include Sidekiq::Worker

  def perform
    Ecommerce::PayLink.due_to_expire.find_each(&:expire!)
  end
end
