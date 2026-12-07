# frozen_string_literal: true

module Boards
  module Action
    class BuildTopicBoardMembershipsMap < Service::ActionBase
      option :topics
      option :guardian

      # Returns a hash in the format:
      #
      # {
      #   topic_id => {
      #     board_id => [cards]
      #   }
      # }
      #
      # With the board & column details preloaded for
      # each card.
      def call
        topic_ids = Array(topics).map(&:id)
        return {} if topic_ids.empty?

        cards = Boards::Card.topic.with_column.where(topic_id: topic_ids).to_a
        return {} if cards.empty?

        allowed_board_ids = readable_board_ids(cards.map(&:board_id).uniq)
        return {} if allowed_board_ids.empty?

        cards.select! { |card| allowed_board_ids.include?(card.board_id) }
        return {} if cards.empty?

        ActiveRecord::Associations::Preloader.new(
          records: cards,
          associations: %i[column board],
        ).call

        cards
          .group_by(&:topic_id)
          .transform_values do |topic_cards|
            topic_cards
              .group_by(&:board_id)
              .sort_by do |_, board_cards|
                [board_cards.first.board.name.downcase, board_cards.first.board_id]
              end
              .to_h
          end
      end

      private

      def readable_board_ids(board_ids)
        member_boards = Boards::Board.with_any_acl_permissions(guardian, %w[view edit manage])
        anonymous_boards = Boards::Board.with_any_acl_permissions(Guardian.new, %w[view])

        member_boards.or(anonymous_boards).where(id: board_ids).pluck(:id).to_set
      end
    end
  end
end
