class AddExpirationDateToProducts < ActiveRecord::Migration[7.0]
  # Optional best-before date. The daily Slack report lists products expiring
  # within 90 days (or already expired) until this date is changed.
  def change
    add_column :ecommerce_products, :expiration_date, :date
    add_index :ecommerce_products, :expiration_date
  end
end
