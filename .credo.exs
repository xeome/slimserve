# Merged onto Credo's own defaults: only what differs from them is here.
%{
  configs: [
    %{
      name: "default",
      checks: %{
        extra: [{Credo.Check.Design.TagTODO, [exit_status: 0]}],
        disabled: [
          # Rewritten by Styler (its docs/credo.md), so mix format --check-formatted enforces them
          {Credo.Check.Consistency.ParameterPatternMatching, []},
          {Credo.Check.Readability.AliasOrder, []},
          {Credo.Check.Readability.LargeNumbers, []},
          {Credo.Check.Readability.ModuleDoc, []},
          {Credo.Check.Readability.ParenthesesOnZeroArityDefs, []},
          {Credo.Check.Readability.PipeIntoAnonymousFunctions, []},
          {Credo.Check.Readability.PreferImplicitTry, []},
          {Credo.Check.Readability.StringSigils, []},
          {Credo.Check.Readability.UnnecessaryAliasExpansion, []},
          {Credo.Check.Readability.WithSingleClause, []},
          {Credo.Check.Refactor.CondStatements, []},
          {Credo.Check.Refactor.FilterCount, []},
          {Credo.Check.Refactor.MapJoin, []},
          {Credo.Check.Refactor.NegatedConditionsInUnless, []},
          {Credo.Check.Refactor.NegatedConditionsWithElse, []},
          {Credo.Check.Refactor.RedundantWithClauseResult, []},
          {Credo.Check.Refactor.UnlessWithElse, []},
          {Credo.Check.Refactor.WithClauses, []},
          {Credo.Check.Design.AliasUsage, []},
          {Credo.Check.Readability.MaxLineLength, []},
          {Credo.Check.Readability.RedundantBlankLines, []},
          {Credo.Check.Readability.TrailingBlankLine, []},
          {Credo.Check.Readability.TrailingWhiteSpace, []},
          {Credo.Check.Refactor.Apply, []}
        ]
      }
    }
  ]
}
