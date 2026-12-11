class StorySegment < ApplicationRecord
  # after_save if: -> { saved_change_to_name? || saved_change_to_ingredients? } do
  #   set_content
  #   set_photo
  # end
  default_scope { order(order: :asc)}
  scope :from_ai, -> {where(role: :assistant)}
  scope :from_user, -> {where(role: :user)}
  has_one_attached :photo

  belongs_to :story
  has_many :flashcards


  def first_paragraph
    begin
      JSON.parse(self.message).fetch("paragraphs").first
    rescue
      nil
    end
  end

  def all_paragraphs
    begin
      JSON.parse(self.message).fetch("paragraphs")
    rescue
      nil
    end
  end

  def safe_message
      JSON.parse(message)
    rescue
      message
  end

  def set_photo(prompt)
    image_data = OpenaiService.generate_image(prompt)
    photo.purge if photo.attached?
    photo.attach(
      io: StringIO.new(image_data),
      filename: "#{id}.#{OpenaiService::IMAGE_EXTENSION}",
      content_type: OpenaiService::IMAGE_CONTENT_TYPE
    )
    photo
  end

  # Generates an image and uploads it as a standalone blob (not yet attached
  # to any segment). Used for pre-generated branches that may never be chosen.
  # Returns the blob's signed id, which can later be passed to #attach_photo_blob.
  def self.upload_generated_image(prompt)
    image_data = OpenaiService.generate_image(prompt)
    ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(image_data),
      filename: "segment-#{SecureRandom.hex(6)}.#{OpenaiService::IMAGE_EXTENSION}",
      content_type: OpenaiService::IMAGE_CONTENT_TYPE
    ).signed_id
  end

  def attach_photo_blob(signed_blob_id)
    blob = ActiveStorage::Blob.find_signed(signed_blob_id)
    photo.attach(blob) if blob
  end
end
