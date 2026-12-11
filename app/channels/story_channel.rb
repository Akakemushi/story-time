class StoryChannel < ApplicationCable::Channel
  # CreateNewStoryJob can finish (or fail and destroy the story) before the
  # loading screen's websocket subscribes, in which case its redirect broadcast
  # is missed. Stream first, then check current state and tell the client
  # directly so it never sits on the loading screen forever.
  def subscribed
    story = Story.find_by(id: params[:id])
    unless story
      transmit({ action: "redirect", path: Rails.application.routes.url_helpers.new_story_path(generation_failed: 1) })
      return
    end

    stream_for story
    if story.story_segments.from_ai.exists?
      transmit({ action: "redirect", path: Rails.application.routes.url_helpers.story_path(story) })
    end
  end

  def unsubscribed
    # Any cleanup needed when channel is unsubscribed
  end
end
