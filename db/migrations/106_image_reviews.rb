# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:image_reviews) do
      primary_key :id
      foreign_key :community_id, :communities, null: false, on_delete: :cascade
      String :code, null: false, size: 32
      String :endpoint_id, null: false, size: 255
      String :native_id, null: false, size: 255
      String :adapter, null: false, size: 32
      String :account, null: false, size: 255
      String :route_key, null: false, size: 255
      String :state, null: false, size: 16
      String :payload, text: true
      DateTime :expires_at, null: false
      index :code, unique: true
      index %i[community_id endpoint_id native_id], unique: true, name: :image_reviews_source_idx
      index :expires_at
    end
  end
end
