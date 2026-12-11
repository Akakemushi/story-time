class LoadingScreensController < ApplicationController
  def index
    if params[:story_id].present?
      @story = Story.find_by(id: params[:story_id])
      # The job failed and destroyed the story before we got here.
      return redirect_to new_story_path(generation_failed: 1) unless @story
      # The job already finished before we got here.
      return redirect_to story_path(@story) if @story.story_segments.from_ai.exists?
    end
    @segment = params[:segment_id].present? ? StorySegment.find(params[:segment_id]) : nil
  end

  def test
    StoryChannel.broadcast_to(Story.last, {test: "something"}.to_json)
  end
end
