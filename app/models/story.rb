class Story < ApplicationRecord
  belongs_to :user
  belongs_to :prompt_template
  has_many :story_segments, dependent: :destroy

  attr_accessor :length, :english_difficulty, :keywords

  # Genre used to pick the art style. Stories created before the `genre`
  # column existed fall back to the genre written into their system prompt.
  def art_genre
    genre.presence || system_prompt.to_s[/genre of the STORY will be (?:an? )?([\w-]+)/, 1]
  end

  # validates :title, presence: true
  # validates :system_prompt, presence: true
end
