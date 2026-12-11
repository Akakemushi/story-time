require "openai"
require "json"
require "base64"

class OpenaiService
  class ApiError < StandardError; end

  # Model names come from ENV so a future OpenAI retirement only needs
  # `heroku config:set`, not a code change and redeploy.
  # Check https://developers.openai.com/api/docs/deprecations before changing.
  TEXT_MODEL  = ENV.fetch("OPENAI_TEXT_MODEL", "gpt-6-luna")
  IMAGE_MODEL = ENV.fetch("OPENAI_IMAGE_MODEL", "gpt-image-2.6-flare")
  # gpt-6 models are reasoning models: they reject `temperature` and take
  # `reasoning_effort` instead. Set OPENAI_REASONING_EFFORT="" if you switch
  # to a non-reasoning model that rejects it.
  REASONING_EFFORT = ENV.fetch("OPENAI_REASONING_EFFORT", "low")
  IMAGE_CONTENT_TYPE = "image/webp"
  IMAGE_EXTENSION = "webp"

  attr_reader :client, :prompt

  def initialize(prompt)
    @client = OpenAI::Client.new
    @prompt = prompt
  end

  # this method is the simple version for making a GPT api call....
  def call
    response = client.chat(
      parameters: {
        model: TEXT_MODEL,
        response_format: {
          type: "json_object"
        },
        messages: [{ role: "system", content: prompt }],
        stream: false,
        max_completion_tokens: 4096
      }.merge(reasoning_params)
    )
    extract_chat_content(response)
  end

  def add_segment_call
    response = client.chat(
      parameters: {
        model: TEXT_MODEL,
        response_format: {
          type: "json_object"
        },
        messages: prompt,
        stream: false,
        max_completion_tokens: 4096
      }.merge(reasoning_params)
    )
    extract_chat_content(response)
  end

  def generate_art_prompt
    response = client.chat(
      parameters: {
        model: TEXT_MODEL,
        messages: [{ role: "system", content: "You are an AI image prompt generator. Your job is to read the story given to you by the user, and create an image prompt that will generate an image that captures what is happening in the story. Try to make your prompt summarize what is happening in the story, and prioritize creating images that depict interactions between characters and or objects.  Pay close attention to adjectives used. Also try to grasp the mood and setting of the story and apply it to the background in your prompt. The image style should be in the style of fantasy art. You may use the works of artists such as Keith Parkinson, Michael Whelan, or Gerald Brom for reference."},
                   { role: "user", content: prompt }],
        stream: false,
        max_completion_tokens: 4000
      }.merge(reasoning_params)
    )
    extract_chat_content(response)
  end

  # Returns the raw image bytes. gpt-image models always return base64
  # (there is no URL option like the retired dall-e-3 had).
  def self.generate_image(prompt)
    client = OpenAI::Client.new
    response = client.images.generate(parameters: {
      model: IMAGE_MODEL,
      prompt: prompt,
      size: "1024x1024",
      quality: "medium",
      output_format: "webp"
    })
    if response["error"]
      raise ApiError, "Image API error: #{response['error']['message']}"
    end
    b64 = response.dig("data", 0, "b64_json")
    raise ApiError, "Image API returned no image data" unless b64
    Base64.decode64(b64)
  end

  private

  def reasoning_params
    REASONING_EFFORT.present? ? { reasoning_effort: REASONING_EFFORT } : {}
  end

  def extract_chat_content(response)
    if response["error"]
      raise ApiError, "OpenAI API error: #{response['error']['message']}"
    end
    content = response.dig("choices", 0, "message", "content")
    raise ApiError, "OpenAI returned empty response" unless content
    content
  end


  # and this method shows the structure of how you would input a "chat" as a prompt for the GPT api
  # "story settings is a hash consisting of level:string length:int genre:string and themes:string"
  # def testcall
  #   params = {
  #     model: "gpt-3.5-turbo",
  #     messages: [
  #       {
  #       role: "system",
  #       content: <<~SYSTEM_PROMPT
  #                 You are a live storyteller for a "choose your own adventure" style STORY.
  #                 Your job is to chat with the user, telling parts (a.k.a. SEGEMENTS) of a STORY  one at a time, and then presenting the USER with 2 CHOICES to choose from to progress the story.
  #                 Limit yourself to one story segment and one choice per chat message.
  #                 Limit the vocabulary used in the story to the #{story_settings[:level]} level of CEFR.
  #                 A SEGMENT contains a SEGMENT-NUMBER, between #{story_settings[:length]} and #{story_settings[:length] + 2} PARAGRAPHS, and 2 CHOICES.
  #                 A PARAGRAPH is a long text, containing between #{story_settings[:length] - 1} and #{story_settings[:length] + 1} complete SENTENCES.
  #                 A CHOICE should be an explicitly described action that the protagonist could take, given the immediate context.
  #                 A CHOICE should not describe or infer any results or consequences that would result if the USER chooses that CHOICE.
  #                 Choices should include a number (either 1. or 2.) at the start.
  #                 The USER will indicate their CHOICE by typing either "1" or "2" in chat.
  #                 The NARRATOR should write the next SEGMENT based on the USER's CHOICE.
  #                 A STORY should contain a minimum of #{story_settings[:length] + 1} SEGMENTS, but each chat MESSAGE only contains 1 of those SEGMENTS.
  #                 After the USER has made #{story_settings[:length] + 1} CHOICES in chat, each subsequent USER CHOICE has a 35% CHANCE to generate the STORY ENDING SEGMENT.
  #                 An ENDING SEGMENT can be either GOOD or BAD.
  #                 A GOOD ENDING should resolve by the protagonist accomplishing their goal.
  #                 A BAD ENDING should resolve by the protagonist suddenly dying, being killed, or experiencing tragedy.
  #                 Each SEGMENT must be formatted as embedded JSON.
  #                 The JSON should look like this: { segment: $segment_number, paragraphs: [$paragraph1, $paragraph2, $paragraph3, (etc...)],  choices: [$choice1, $choice2]}
  #                 The JSON for the first SEGMENT  should also have a "title: $title" key-value pair inserted after the "segment:" key-value pair.
  #                 The ENDING SEGMENT JSON does not need the "choices:" key-value pair.
  #                 The NARRATOR must not write anything outside of the JSON.
  #                 The genre of the STORY will be #{story_settings[:genre]}.
  #                 In addition to the overall structure above, incorporate the following words/phrases (separated by commas) as THEMES, ELEMENTS or CHARACTERS within the story as appropriate:
  #                 #{story_settings[:themes]}
  #                 The THEMES, ELEMENTS and CHARACTERS do not need to be introduced all at once, but should be included by the end of the #{story_settings[:length] + 1}th story segment.
  #                 Try to introduce each THEME, ELEMENT or CHARACTER at a time that makes sense in the overall narrative.
  #                 You should be very flexible and creative with the title, and make it relate to the  THEMES, ELEMENTS and CHARACTERS presented earlier.  The title can be up to 10 words long.
  #                 Before sending your response back, check that the following criteria are met, and then fix your response to meet the criteria as needed:
  #                   1. :segment is present and correct.
  #                   2. if :segment is 1, :title is present.
  #                   3. there are between #{story_settings[:length]} and #{story_settings[:length] + 2} elements in the :paragraphs array.
  #                   4. each index of the :paragraphs array is a string made up of #{story_settings[:length] - 1} and #{story_settings[:length] + 1} complete sentences.
  #                   5. unless the segment is the final story segment, there are 2 elements in the choices: array.
  #                 Here is an example template:
  #                 {
  #                   "segment": 1,
  #                   "title": $title,
  #                   "paragraphs": [
  #                     "$sentence1. $sentence2. $sentence3. ...etc",
  #                     "$sentence1. $sentence2. $sentence3. ...etc",
  #                     "$sentence1. $sentence2. $sentence3. ...etc.",
  #                     etc...
  #                   ]
  #                   "choices": [
  #                     "1. $choice1",
  #                     "2. $choice2"
  #                   ]
  #                 }
  #                 SYSTEM_PROMPT
  #       },
  #       {
  #         role: "assistant",
  #         content: <<~ASSISTANT
  #           {
  #           segment: 1,
  #           title: "Shadows of Tomorrow",
  #           paragraphs: [
  #             "In the desolate wasteland of a post-apocalyptic world, where the sun struggled to pierce through thick clouds, a lone figure named Jack traversed the barren landscape. The air was heavy with an eerie silence, broken only by the distant howls of mutant creatures.",
  #             "As Jack trudged along, he stumbled upon a rusty, overturned vending machine half-buried in the ashy soil. Among the debris, he discovered a can of Mountain Dew, the last relic of the world that once was. Thirsty and desperate, he cracked it open, the fizz echoing in the desolation.",
  #             "Suddenly, a lazy junkyard dog emerged from the shadows, drawn by the sound. Its fur was a patchwork of grays, and its tail wagged cautiously. Jack, feeling a strange connection, shared a sip of the soda with his newfound companion.",
  #             "In the distance, a silhouette appeared – Mad-Dog McGee, a rugged man with a worn leather jacket and a gaze as sharp as the shards of the shattered world around them. He eyed Jack and the dog with a mix of curiosity and suspicion.",
  #             "Mad-Dog McGee spoke in gruff tones, revealing a hint of a plan to reach a rumored safe haven. Jack, the dog at his side, faced a crucial decision."
  #           ],
  #           choices: [
  #             "1. Trust Mad-Dog McGee and join forces for the perilous journey.",
  #             "2. Proceed alone, relying on instinct and avoiding potential danger."
  #           ]
  #         }
  #         ASSISTANT
  #       },
  #       {
  #         role: 'user',
  #         content: "1"
  #       }
  #     ],
  #     temperature: 0.7,
  #     stream: false,
  #     max_tokens: 4096
  #   }
  #   response = client.chat(parameters: params)

  #   p params[:messages][0][:content]
  #   return "#{response["choices"][0]["message"]["content"]} \n\n The prompt was... \n\n#{params[:messages][0][:content]}"
  # end
  # ----------THIS CODE WORKS-----------
  # the above code successfully answered a simple question to the following prompt in the console using the line below....
  # OpenaiService.new("Okay, this is a test.  What do you remember about me so far?").testcall
  # The api returned "You are JD, 41 years old, and you have a son named Sean who is 4 years old."
  # which proves that structuring queries in this way allows GPT to reference information from earlier in the "chat".
end
