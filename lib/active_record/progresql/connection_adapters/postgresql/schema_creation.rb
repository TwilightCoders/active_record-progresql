# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    module ConnectionAdapters
      module PostgreSQL
        # Appends the ProgreSQL GLOBAL keyword to a spanning index's DDL.
        #
        # Per the fork grammar (`IndexStmt: ... where_clause opt_global`), GLOBAL is the
        # final token of a CREATE [UNIQUE] INDEX statement, so we append it to the SQL AR
        # already built rather than re-implementing the visitor. The flag is read off the
        # IndexDefinition (set by SchemaStatements#add_index_options). A LOCAL index — the
        # default, flag unset — is emitted unchanged.
        module SchemaCreation
          def visit_CreateIndexDefinition(o)
            sql = super
            sql = "#{sql} GLOBAL" if o.index.respond_to?(:global?) && o.index.global?
            sql
          end
        end
      end
    end
  end
end
