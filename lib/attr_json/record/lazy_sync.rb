# frozen_string_literal: true

require 'set'

module AttrJson
  module Record
    # Syncing a record's json attributes to its rails attributes reads the whole
    # container and builds every nested model. A record loaded from the db puts
    # that off: it starts with nothing synced, and syncs
    #
    # * one attribute, when its value is read or written through our getter and
    #   setter, or through a rails method that is about one attribute
    # * all that are left, before a rails method that reads, copies, freezes or
    #   replaces all the rails attributes, and before the container is handed
    #   out, since a caller can change values through it
    #
    # so that nothing a caller can observe depends on when the sync happened.
    # A new record, a record after a save and a record after a reload sync
    # right away.
    #
    # Everything this needs from Rails is a public method, overridden below to
    # sync first and then call `super`:
    #
    #   syncs one attribute     read_attribute, write_attribute, attribute_was,
    #                           attribute_changed?, name_before_type_cast, ...
    #   syncs all that are      attributes, dup, clone, becomes, freeze, destroy,
    #   left                    delete, touch, encode_with, pretty_print, a save,
    #                           changed_attribute_names_to_save,
    #                           and the container's json_attributes,
    #                           json_attributes= and json_attributes_change
    #   syncs none, only        changed?, changes, has_changes_to_save?, ...
    #   reads the containers
    #
    # Code that reads a rails attribute some other way, such as `_read_attribute`,
    # sees a default until the attribute is synced. Rails itself does that in
    # three places where a json attribute can be:
    #
    # * the reader that `alias_attribute` generates
    # * the keys of an association
    # * the records of a collection association, when it is loaded with some
    #   of them in memory already (from Rails 7.1)
    #
    # A class with an alias for a json attribute, or with an association that
    # has a json attribute of the class for a key, syncs on load. For the third
    # place see changed_attribute_names_to_save below. Any class can choose to
    # sync on load:
    #
    #     def self.attr_json_lazy_sync?
    #       false
    #     end
    module LazySync
      extend ActiveSupport::Concern

      included do
        # A save replaces the rails attributes with new objects, and a transaction
        # rollback brings the old ones back: they have to be synced by now.
        before_save do
          attr_json_sync_if_unsynced
        end
      end

      # Some rails methods are not in every Rails version we support. (Asking
      # ActiveRecord::Base here would load it too early.)
      before_type_cast = ActiveRecord::AttributeMethods::BeforeTypeCast

      # Rails methods about one attribute, given its name.
      one_attribute_methods = %i[
        read_attribute read_attribute_before_type_cast attribute_present? attribute_for_inspect
        attribute_was attribute_in_database attribute_changed_in_place? attribute_change_to_be_saved
      ]
      one_attribute_methods << :read_attribute_for_database if before_type_cast.method_defined?(:read_attribute_for_database)

      one_attribute_methods.each do |method_name|
        define_method(method_name) do |attr_name, &block|
          attr_json_sync_attribute_if_unsynced(attr_name)
          super(attr_name, &block)
        end
      end

      def write_attribute(attr_name, value)
        attr_json_sync_attribute_if_unsynced(attr_name)
        super
      end

      %i[attribute_changed? will_save_change_to_attribute?].each do |method_name|
        define_method(method_name) do |attr_name, **options|
          attr_json_sync_attribute_if_unsynced(attr_name)
          super(attr_name, **options)
        end
      end

      # Rails methods that read all rails attributes (attributes, pretty_print,
      # encode_with), copy or share them (dup, clone, becomes), make them
      # unwritable (freeze, destroy, delete), or like a save replace them (touch).
      all_attributes_methods = %i[attributes attributes_before_type_cast dup freeze destroy delete]
      all_attributes_methods << :attributes_for_database if before_type_cast.method_defined?(:attributes_for_database)
      # Not one of those, but what Rails calls on a record that a collection
      # association has in memory, right before it copies the attributes of the
      # same row, newly loaded, over that record. From Rails 7.1 it writes them
      # with `_write_attribute`, which is not ours to override: an unsynced
      # record would take each value for a change. Synced, it gets the values
      # it has. (CollectionAssociation#merge_target_lists. Spec: "a record that
      # Rails merges into a collection association".)
      all_attributes_methods << :changed_attribute_names_to_save
      # Rails main also reads the newly loaded row with `_read_attribute`, and
      # this is the only method it calls on that record first. (`release`, as
      # 8.2.0.alpha comes before 8.2.)
      all_attributes_methods << :attribute_names if ActiveRecord.version.release >= Gem::Version.new("8.2")
      # Later Rails #inspect uses #attribute_for_inspect, and with #inspect
      # overridden would pretty_print differently.
      all_attributes_methods << :inspect if ActiveRecord.version < Gem::Version.new("6.1")

      all_attributes_methods.each do |method_name|
        define_method(method_name) do
          attr_json_sync_if_unsynced
          super()
        end
      end

      def pretty_print(pp)
        attr_json_sync_if_unsynced
        super
      end

      def encode_with(coder)
        attr_json_sync_if_unsynced
        super
      end

      def clone(**options)
        attr_json_sync_if_unsynced
        super
      end

      def touch(*names, **options)
        attr_json_sync_if_unsynced
        super
      end

      # Later Rails runs after_initialize on the record we become when it has
      # our rails attributes already. It then believes it was just loaded, where
      # it used to sync.
      def becomes(klass)
        attr_json_sync_if_unsynced
        super.tap do |became|
          became.attr_json_sync_to_rails_attributes if became.instance_variable_get(:@attr_json_lazily_synced)
        end
      end

      # Dirty tracking of the whole record needs no sync, as an attribute nobody
      # touched has no changes. But Rails only sees a change in a container it
      # has read, such as defaults for keys the db did not have.
      %i[
        changed? changed changes changed_attributes attributes_in_database
        has_changes_to_save? changes_to_save
      ].each do |method_name|
        define_method(method_name) do
          attr_json_read_containers if @attr_json_lazily_synced
          super()
        end
      end

      # Not lazily: a transaction rollback can bring back the rails attributes
      # from before the reload, which are synced.
      def reload(*)
        super.tap { attr_json_sync_to_rails_attributes }
      end

      def attr_json_sync_to_rails_attributes
        @attr_json_lazily_synced = nil
        super
      end

      private

      # @attr_json_lazily_synced is nil, unless this record syncs lazily and is
      # not done: then it has the names of the attributes synced so far.

      # In after_initialize. True if this record will sync lazily. (A `dup` is
      # also persisted? here, but has the instance variable from its source.)
      def attr_json_start_lazy_sync
        return false unless persisted? && !instance_variable_defined?(:@attr_json_lazily_synced) && self.class.attr_json_lazy_sync?

        @attr_json_lazily_synced = Set.new
        true
      end

      def attr_json_sync_attribute_if_unsynced(attr_name)
        synced = @attr_json_lazily_synced
        return if synced.nil? || !attr_name.respond_to?(:to_sym)

        registry = self.class.attr_json_registry
        definition = registry[attr_name]
        if definition.nil?
          # someone with the container can change values before we synced them
          attr_json_sync_if_unsynced if registry.container_attribute?(attr_name)
          return
        end
        return if synced.include?(definition.name)

        attr_json_without_lazy_sync do
          attr_json_sync_from_container(definition.container_attribute, [definition])
        end
        synced << definition.name
        @attr_json_lazily_synced = nil if synced.size == registry.definitions.size
      end

      def attr_json_sync_if_unsynced
        synced = @attr_json_lazily_synced
        return if synced.nil?

        attr_json_without_lazy_sync do
          attr_json_sync_definitions(self.class.attr_json_registry.definitions.reject { |d| synced.include?(d.name) })
        end
        @attr_json_lazily_synced = nil
      end

      # The sync itself, and our getters and setters, use the rails methods
      # above, which would otherwise start a sync.
      def attr_json_without_lazy_sync
        synced, @attr_json_lazily_synced = @attr_json_lazily_synced, nil
        yield
      ensure
        @attr_json_lazily_synced = synced
      end

      def attr_json_read_containers
        attr_json_without_lazy_sync do
          self.class.attr_json_registry.container_attributes.each do |container_attribute|
            public_send(container_attribute) if has_attribute?(container_attribute)
          end
        end
      end

      # The container, for our getter and setter of an attribute they synced:
      # its public reader would sync the others.
      def attr_json_container(container_attribute)
        return public_send(container_attribute) if @attr_json_lazily_synced.nil?

        attr_json_without_lazy_sync { public_send(container_attribute) }
      end

      class_methods do
        # Whether records of this class loaded from the db sync lazily. Override
        # to return false for a class that should sync on load.
        #
        # Not when Rails reads a json attribute of this class directly, with
        # nothing for us to override: in the reader alias_attribute generates,
        # and as a key of an association.
        def attr_json_lazy_sync?
          attribute_aliases.each_value { |name| return false if attr_json_registry.has_attribute?(name) }
          reflect_on_all_associations.each { |reflection| return false if attr_json_association_key?(reflection) }
          true
        end

        private

        # Whether a key that this class holds for the association is a json
        # attribute: the foreign key (and type) of a belongs_to, or what another
        # association has for its `primary_key`.
        def attr_json_association_key?(reflection)
          if reflection.macro == :belongs_to
            attr_json_key?(reflection.foreign_key) ||
              (reflection.options[:polymorphic] && attr_json_key?(reflection.foreign_type))
          else
            attr_json_key?(reflection.options[:primary_key])
          end
        end

        # +key+ is a name, several for a composite key, or nil
        def attr_json_key?(key)
          if key.is_a?(Array)
            key.any? { |name| attr_json_registry.has_attribute?(name) }
          else
            !key.nil? && attr_json_registry.has_attribute?(key)
          end
        end

        # Called by attr_json for each attribute. Its getter and setter sync it
        # themselves; these are the other methods rails has for it, and for
        # its container.
        def attr_json_define_lazy_sync_methods(definition)
          name = definition.name
          container_attribute = definition.container_attribute

          _attr_json_lazy_sync_module.module_eval do
            # rails methods for this attribute that we can't override for all attributes at once
            %w[_before_type_cast _for_database _came_from_user? _will_change!].each do |suffix|
              # Rails 6.0 has no `name_for_database`
              next if suffix == "_for_database" && ActiveRecord.version < Gem::Version.new("6.1")

              define_method("#{name}#{suffix}") do
                attr_json_sync_attribute_if_unsynced(name)
                super()
              end
            end

            # Someone with the container can change values in it, or replace it,
            # before we synced them.
            unless method_defined?(container_attribute)
              define_method(container_attribute) do
                attr_json_sync_if_unsynced
                super()
              end

              define_method("#{container_attribute}=") do |value|
                attr_json_sync_if_unsynced
                super(value)
              end

              define_method("#{container_attribute}_change") do
                attr_json_sync_if_unsynced
                super()
              end
            end
          end
        end

        # An anonymous module, as for the getters and setters, so that the
        # class can still override these.
        def _attr_json_lazy_sync_module # :nodoc:
          @_attr_json_lazy_sync_module ||= begin
            mod = Module.new
            include mod
            mod
          end
        end
      end
    end
  end
end
