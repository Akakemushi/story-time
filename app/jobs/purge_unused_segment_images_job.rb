# Deletes branch images that no reader chose.
#
# CreateNewSegmentJob pre-generates BOTH choices for every segment and uploads
# each image as an unattached blob named "segment-*.webp". Only the chosen
# branch's blob is ever attached (StorySegmentsController#create), so the other
# one stays in Cloudinary forever unless it is purged.
#
# Runs daily via sidekiq-cron (config/schedule.yml). Only touches unattached
# "segment-*" blobs older than GRACE_PERIOD, so it never races a reader who is
# still on the page, and never touches avatars or any other uploads.
class PurgeUnusedSegmentImagesJob < ApplicationJob
  queue_as :default

  GRACE_PERIOD = 2.days

  def perform
    purged = 0
    failed = 0

    stale_branch_images.find_each do |blob|
      blob.purge # deletes the file from storage (Cloudinary), then the DB row
      purged += 1
    rescue StandardError => e
      # Leave it for tomorrow's run rather than aborting the whole batch.
      failed += 1
      Rails.logger.warn("[PurgeUnusedSegmentImagesJob] Could not purge blob #{blob.id}: #{e.class}: #{e.message}")
    end

    Rails.logger.info("[PurgeUnusedSegmentImagesJob] Purged #{purged} unused segment images, #{failed} failed.")
  end

  private

  def stale_branch_images
    ActiveStorage::Blob.unattached
      .where("active_storage_blobs.filename LIKE ?", "segment-%")
      .where(active_storage_blobs: { created_at: ...GRACE_PERIOD.ago })
  end
end
