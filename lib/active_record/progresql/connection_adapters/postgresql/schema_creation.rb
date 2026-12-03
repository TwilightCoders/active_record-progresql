# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    module ConnectionAdapters
      module PostgreSQL
        # Appends the ProgreSQL GLOBAL keyword to spanning DDL.
        #
        # In both productions GLOBAL is the final token, so we append it to the SQL AR
        # already built rather than re-implementing the visitor:
        #   • CREATE [UNIQUE] INDEX ... — grammar `IndexStmt: ... where_clause opt_global`
        #   • table-level PRIMARY KEY (...) — grammar `ConstraintElem: ... opt_global`
        #
        # The flag is read off the IndexDefinition / PrimaryKeyDefinition (set upstream by
        # SchemaStatements#add_index_options and TableDefinition#primary_key). A LOCAL
        # index / PK — the default, flag unset — is emitted unchanged.
        module SchemaCreation
          def visit_CreateIndexDefinition(o)
            sql = super
            sql = "#{sql} GLOBAL" if o.index.respond_to?(:global?) && o.index.global?
            sql
          end

          # `UNIQUE (...) [DEFERRABLE ...] GLOBAL`: GLOBAL follows ConstraintAttributeSpec, so it
          # is the last token here too.
          def visit_UniqueConstraintDefinition(o)
            sql = super
            sql = "#{sql} GLOBAL" if o.options[:global]
            sql
          end

          def visit_PrimaryKeyDefinition(o)
            sql = super
            sql = "#{sql} GLOBAL" if o.respond_to?(:global?) && o.global?
            sql
          end
        end
      end
    end
  end
end
