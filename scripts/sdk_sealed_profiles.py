"""Explicit sealed coverage; focused receipts never certify omitted profiles."""

GROUPS = {
    "compiler-data": ([('tests/bl/compiler_data_literal_test.bl', 68), ('tests/bl/compiler_constructor_data_test.bl', 44), ('tests/bl/data_first_order_test.bl', 105)], ['data.first-order']),
    "member-custody": ([('tests/bl/reload/runtime_handle_test.bl', 6), ('tests/bl/source_deftype_field_test.bl', 8), ('tests/bl/class_custody_entries_test.bl', 21), ('tests/bl/contextual_class_activation_test.bl', 26), ('tests/bl/source_class_replay_test.bl', 27), ('tests/bl/source_class_schema_test.bl', 24), ('tests/bl/compiled_class_registry_test.bl', 15), ('tests/bl/class_graph_schema_test.bl', 19), ('tests/bl/exact_member_lease_test.bl', 36), ('tests/bl/code_lease_test.bl', 24)], ['reload.generation', 'datom', 'java.manifest']),
    "sdk-mailbox": ([('tests/bl/source_mailbox_data_test.bl', 22), ('tests/bl/contextual_receive_test.bl', 28), ('tests/bl/contextual_mailbox_sdk_test.bl', 3)], ['proc.mailbox', 'compile.world', 'test.support.source-fixtures']),
    "phase-resolution": ([('tests/bl/phase_resolution_metadata_test.bl', 34)], []),
    "sdk-phase-functions": ([('tests/bl/contextual_sdk_phase_function_test.bl', 35), ('tests/bl/contextual_sdk_set_phase_test.bl', 18), ('tests/bl/contextual_constructor_session_test.bl', 50)], ['compile.sdk', 'compile.world', 'clojure.core-ext', 'clojure.string', 'clojure.set']),
    "sdk-macros": ([('tests/bl/contextual_sdk_macro_test.bl', 49), ('tests/bl/contextual_datum_macro_test.bl', 79), ('tests/bl/contextual_sdk_macro_binding_test.bl', 22), ('tests/bl/contextual_syntax_test.bl', 43)], ['compile.sdk', 'compile.world']),
    "sdk-phase-values": ([('tests/bl/contextual_sdk_phase_value_test.bl', 16)], ['compile.sdk', 'compile.world', 'system.execution', 'reload.runtime']),
    "sdk-bindings": ([('tests/bl/contextual_sdk_selection_test.bl', 77)], ['compile.sdk', 'compile.world', 'clojure.string', 'clojure.set']),
    "imports": ([('tests/bl/contextual_import_test.bl', 25), ('tests/bl/contextual_phase_value_test.bl', 15)], ['compile.world']),
    "compiler-bootstrap-order": ([('tests/bl/compiler_bootstrap_order_test.bl', 4)], []),
    "compiler-entry": ([('tests/bl/compiler_entry_context_test.bl', 106), ('tests/bl/namespace_header_test.bl', 14), ('tests/bl/compiler_contextual_test.bl', 27), ('tests/bl/generation_semantics_test.bl', 18), ('tests/bl/compiler_lexical_consumers_test.bl', 13)], ['expand', 'env', 'connector.google.gdrive', 'connector.microsoft.graph', 'bl.cli', 'bl.doc', 'bl.doc.html', 'bl.profile']),
    "namespace-require": ([('tests/bl/namespace_require_grammar_test.bl', 62), ('tests/bl/namespace_clause_grammar_test.bl', 47)], ['js.build']),
    "namespace-header-imports": ([('tests/bl/contextual_namespace_require_test.bl', 33), ('tests/bl/contextual_phase_capture_test.bl', 9), ('tests/bl/contextual_library_test.bl', 16), ('tests/bl/contextual_library_compat_test.bl', 10), ('tests/bl/contextual_revision_identity_test.bl', 28), ('tests/bl/contextual_binding_test.bl', 141), ('tests/bl/contextual_library_admission_test.bl', 49), ('tests/bl/contextual_rename_test.bl', 22), ('tests/bl/contextual_query_test.bl', 18)], ['compile.world', 'codebase.refactor']),
    "namespace-initialization": ([('tests/bl/contextual_namespace_initialization_test.bl', 34), ('tests/bl/contextual_runtime_value_test.bl', 32)], ['compile.world']),
    "declaration-header": ([('tests/bl/contextual_class_emission_test.bl', 35), ('tests/bl/contextual_class_program_test.bl', 23), ('tests/bl/aot_generated_class_inventory_test.bl', 24), ('tests/bl/contextual_class_link_test.bl', 41), ('tests/bl/compiler_class_lexical_test.bl', 35), ('tests/bl/compiler_class_preparation_test.bl', 52), ('tests/bl/contextual_class_catalog_test.bl', 38), ('tests/bl/compiler_class_declaration_test.bl', 67), ('tests/bl/record_physical_target_test.bl', 43), ('tests/bl/record_declaration_test.bl', 103), ('tests/bl/contextual_declaration_header_test.bl', 24), ('tests/bl/js_declaration_header_test.bl', 23)], ['expand-source', 'expand', 'js.build', 'reload.generated-class']),
    "factory-admission": ([('tests/bl/contextual_runtime_test.bl', 41), ('tests/bl/contextual_owner_activation_test.bl', 7), ('tests/bl/contextual_serving_test.bl', 28), ('tests/bl/sdk_lambda_origin_test.bl', 2), ('tests/bl/contextual_factory_admission_test.bl', 42), ('tests/bl/contextual_class_membership_test.bl', 34), ('tests/bl/contextual_loader_instance_test.bl', 20), ('tests/bl/contextual_loader_failure_test.bl', 29), ('tests/bl/contextual_parent_admission_test.bl', 16), ('tests/bl/contextual_allocation_custody_test.bl', 25), ('tests/bl/contextual_profile_recovery_test.bl', 13), ('tests/bl/contextual_realm_retirement_test.bl', 32), ('tests/bl/contextual_session_retirement_test.bl', 43), ('tests/bl/realm_code_lifetime_test.bl', 32), ('tests/bl/closed_etf_test.bl', 150), ('tests/bl/contextual_unit_recipe_test.bl', 95), ('tests/bl/reload/generation_preparation_state_test.bl', 25), ('tests/bl/native_source_instance_test.bl', 23), ('tests/bl/contextual_instance_factory_test.bl', 27), ('tests/bl/contextual_instance_owner_test.bl', 68)], ['compile.world', 'system.phase', 'codebase.phase', 'reload.generation', 'vm.core', 'vm.manager', 'vm.realm', 'vm.session', 'vm.client', 'test.support.source-fixtures', 'proc.evolve', 'proc.message-domain', 'reload.state', 'bl.cli', 'bl.world']),
    "lexical-scope": ([('tests/bl/contextual_lexical_scope_test.bl', 103), ('tests/bl/contextual_try_test.bl', 56), ('tests/bl/lower_try_operand_test.bl', 9), ('tests/bl/core_aot_test.bl', 16)], ['expand', 'codebase.refactor', 'java.manifest']),
    "namespace-exports": ([('tests/bl/contextual_namespace_exports_test.bl', 49)], ['compile.world', 'system.phase', 'codebase.phase']),
    "binding-reference": ([('tests/bl/contextual_binding_anf_test.bl', 112)], ['expand', 'system.ir', 'codebase.phase', 'js.emit']),
    "physical-declaration": ([('tests/bl/compiler_physical_declaration_test.bl', 24)], []),
    "boot-isolation": ([('tests/bl/contextual_boot_isolation_test.bl', 1)], []),
    "canonical-calls": ([('tests/bl/canonical_call_consumers_test.bl', 18), ('tests/bl/reload/registration_test.bl', 23), ('tests/bl/reload/pattern_admission_test.bl', 16), ('tests/bl/reload/source_producer_test.bl', 29), ('tests/bl/reload/reconcile_residual_structural_test.bl', 43), ('tests/bl/system/linear_call_view_test.bl', 16), ('tests/bl/optimizer_canonical_invocation_test.bl', 4), ('tests/bl/system/analysis_alias_context_test.bl', 4), ('tests/bl/reload/initializer_call_view_test.bl', 31)], ['reload.initializer', 'optimize', 'system.linear', 'js.actor', 'system.smt', 'termination', 'reload.reconcile-recipe', 'reload.reconcile-values', 'reload.registration']),
    "pattern-operands": ([('tests/bl/system/ir_test.bl', 19), ('tests/bl/system/anf_arity_test.bl', 78), ('tests/bl/system/suspension_test.bl', 13), ('tests/bl/system/footprint_anf_test.bl', 66), ('tests/bl/reload/closed_function_test.bl', 14)], ['system.arity.anf', 'system.suspension', 'system.footprint', 'reload.closed-function']),
    "lsp-calls": ([('tests/bl/system/lsp_test.bl', 59), ('tests/bl/system/lsp_clause_test.bl', 16)], ['lsp']),
    "typed-analysis": ([('tests/bl/typed_analysis_boundary_test.bl', 12)], ['typed']),
    "ownership": ([('tests/bl/system/ownership_test.bl', 138)], ['compile.world']),
    "ownership-calls": ([('tests/bl/system/ownership_calls_test.bl', 123)], ['compile.world']),
    "native-outcomes": ([('tests/bl/system/ownership_native_test.bl', 207)], ['system.ownership']),
    "vectors": ([('tests/bl/vector_get_default_test.bl', 65)], []),
    "handoffs": ([('tests/bl/native_execution_handoff_test.bl', 46)], []),
    "loops": ([('tests/bl/system/ownership_loops_test.bl', 77)], ['compile.world']),
    "af": ([('tests/bl/system/af_worklist_test.bl', 75)], ['system.gfp']),
    "capacity": ([('tests/bl/proc_callback_capacity_test.bl', 101)], ['proc.callback', 'system.ownership']),
    "supervisor-context": ([('tests/bl/proc/supervisor_context_test.bl', 32), ('tests/bl/sdk_runtime_owner_context_test.bl', 7), ('tests/bl/native_server_initializer_extent_test.bl', 19), ('tests/bl/system/evidence_test.bl', 18)], ['data.bounded-cache', 'data.cache-pool', 'system.evidence', 'proc.task']),
    "generation-retirement": ([('tests/bl/reload/live_test.bl', 22), ('tests/bl/native_execution_scoped_retirement_test.bl', 32), ('tests/bl/reload/preparation_owner_origin_test.bl', 29), ('tests/bl/native_parent_start_lifetime_test.bl', 6)], ['reload.generation', 'reload.execution', 'vm.manager', 'reload.state', 'proc.evolve']),
    "message-context": ([('tests/bl/native_execution_callback_analysis_test.bl', 16)], ['proc.message-domain', 'test.support.source-fixtures']),
    "returns": ([('tests/bl/server_return_model_test.bl', 10)], []),
    "clauses": ([('tests/bl/execution_clause_identity_test.bl', 5), ('tests/bl/execution_entry_producer_test.bl', 47)], []),
    "constructor-calls": ([('tests/bl/reload/reconcile_callsite_test.bl', 5)], ['reload.reconcile-callsite', 'proc.reconcile-runtime']),
    "solver-frames": ([('tests/bl/execution_solver_protocol_test.bl', 71)], []),
    "solver-lifetime": ([('tests/bl/execution_solver_lifetime_test.bl', 47)], []),
    "solver-retirement": ([('tests/bl/system/z3_retirement_test.bl', 9)], ['z3pool']),
    "filesystem": ([('tests/bl/file_lock_test.bl', 15), ('tests/bl/build_claim_reentrant_test.bl', 77)], []),
    "filesystem-operations": ([('tests/bl/build_custody_operations_test.bl', 71)], ['selfbuild']),
    "filesystem-refresh": ([('tests/bl/vm/native_refresh_test.bl', 43), ('tests/bl/native_runtime_custody_test.bl', 17)], ['vm.native', 'build', 'artifact', 'bl.artifacts']),
    "filesystem-regressions": ([('tests/bl/build_custody_regressions_test.bl', 30)], ['deps-compile', 'selfbuild']),
}
BOUNDARIES = {
    'unit-metadata': ['compiler-data', 'member-custody', 'sdk-mailbox', 'sdk-bindings', 'sdk-phase-values', 'sdk-macros', 'sdk-phase-functions', 'phase-resolution', 'namespace-header-imports', 'namespace-require', 'lexical-scope', 'factory-admission', 'clauses', 'declaration-header'], 'source-and-class-proof': ['compiler-data', 'member-custody', 'handoffs', 'capacity', 'pattern-operands', 'declaration-header'],
    'preboot-identity': ['compiler-data', 'member-custody', 'sdk-mailbox', 'sdk-bindings', 'sdk-phase-values', 'sdk-macros', 'sdk-phase-functions', 'phase-resolution', 'namespace-header-imports', 'namespace-require', 'lexical-scope', 'compiler-bootstrap-order', 'factory-admission', 'clauses', 'filesystem', 'boot-isolation', 'physical-declaration', 'declaration-header'], 'sealed-loader': ['compiler-data', 'member-custody', 'sdk-mailbox', 'sdk-bindings', 'sdk-phase-values', 'sdk-macros', 'sdk-phase-functions', 'phase-resolution', 'factory-admission', 'declaration-header'],
    'constructor-and-scope': ['compiler-data', 'member-custody', 'sdk-mailbox', 'sdk-bindings', 'sdk-phase-values', 'sdk-macros', 'sdk-phase-functions', 'phase-resolution', 'namespace-header-imports', 'namespace-require', 'lexical-scope', 'compiler-bootstrap-order', 'factory-admission', 'namespace-exports', 'imports', 'compiler-entry', 'namespace-initialization', 'declaration-header', 'physical-declaration', 'binding-reference', 'native-outcomes', 'constructor-calls'], 'artifact-profile-and-cache': ['compiler-data', 'member-custody', 'sdk-mailbox', 'sdk-bindings', 'sdk-phase-values', 'sdk-macros', 'sdk-phase-functions', 'phase-resolution', 'namespace-header-imports', 'namespace-require', 'factory-admission', 'namespace-exports', 'imports', 'declaration-header'],
    'native-custody': ['factory-admission', 'compiler-data', 'member-custody', 'sdk-mailbox', 'sdk-bindings', 'sdk-phase-values', 'sdk-macros', 'sdk-phase-functions', 'phase-resolution', 'pattern-operands', 'canonical-calls', 'native-outcomes', 'handoffs', 'capacity', 'supervisor-context', 'generation-retirement', 'message-context', 'declaration-header'],
    'record-representation': ['compiler-data', 'member-custody', 'factory-admission', 'returns', 'declaration-header'], 'contextual-pipeline-identity': ['compiler-data', 'member-custody', 'sdk-mailbox', 'sdk-bindings', 'sdk-phase-values', 'sdk-macros', 'sdk-phase-functions', 'phase-resolution', 'namespace-header-imports', 'namespace-require', 'compiler-bootstrap-order', 'factory-admission', 'namespace-exports', 'imports', 'compiler-entry', 'namespace-initialization', 'declaration-header', 'physical-declaration', 'binding-reference', 'clauses'],
    'contextual-analysis-reports': ['compiler-data', 'member-custody', 'phase-resolution', 'namespace-header-imports', 'namespace-require', 'lexical-scope', 'pattern-operands', 'canonical-calls', 'lsp-calls', 'typed-analysis', 'namespace-exports', 'binding-reference', 'ownership', 'ownership-calls', 'native-outcomes', 'loops', 'af', 'declaration-header'],
    'vector-lookup-default': ['vectors'], 'finite-cleanup-progress': ['loops', 'af'],
    'constructor-evaluation-order': ['returns'], 'execution-clause-identity': ['clauses'],
    'solver-command-frames': ['solver-frames', 'solver-lifetime', 'solver-retirement'],
    'filesystem-custody': ['filesystem', 'filesystem-operations', 'filesystem-refresh', 'filesystem-regressions'],
}
PIPELINE = {'unit-metadata', 'source-and-class-proof', 'sealed-loader', 'constructor-and-scope',
            'artifact-profile-and-cache', 'contextual-pipeline-identity', 'contextual-analysis-reports',
            'execution-clause-identity'}
UNIVERSAL = ['fresh-source-free-load', 'new-project-packaged-macro', 'class-image-proof',
             'source-present-loader', 'tamper-before-initialization', 'missing-unit-before-initialization']
SDK_INITIALIZATION = {'unit-metadata', 'source-and-class-proof', 'preboot-identity',
                      'sealed-loader', 'constructor-and-scope', 'native-custody',
                      'contextual-pipeline-identity'}


def plan(boundaries=None):
    chosen = list(BOUNDARIES) if boundaries is None else list(boundaries)
    if not chosen or len(chosen) != len(set(chosen)) or set(chosen) - set(BOUNDARIES):
        raise ValueError('empty, duplicate or unknown sealed boundaries')
    selected = {group for boundary in chosen for group in BOUNDARIES[boundary]}
    groups = [{'id': name, 'tests': [{'path': path, 'assertions': count} for path, count in tests]}
              for name, (tests, _) in GROUPS.items() if name in selected]
    roots = list(dict.fromkeys(root for name, (_, roots) in GROUPS.items() if name in selected for root in roots))
    pipeline = bool(set(chosen) & PIPELINE)
    if pipeline:
        roots = list(dict.fromkeys(['compile.world', 'build', *roots]))
    sdk_initialization = bool(set(chosen) & SDK_INITIALIZATION)
    if sdk_initialization:
        # Generation preparation selects this fixed provider lazily to avoid
        # a require cycle. A Source-free initialization receiver needs its unit.
        roots = list(dict.fromkeys([*roots, 'proc.reg', 'reload.source-guard', 'reload', 'reload.binding']))
    return {'version': 1, 'mode': 'complete' if boundaries is None else 'focused',
            'boundaries': chosen, 'universal': UNIVERSAL, 'pipeline': pipeline, 'roots': roots,
            'sdk-initialization': sdk_initialization,
            'solver': pipeline or any(name.startswith('solver-') for name in selected),
            'groups': groups, 'assertions': sum(row['assertions'] for g in groups for row in g['tests'])}


def validate(plan, receipt):
    if (receipt.get('status') != 'passed' or receipt.get('source-free') is not True
            or receipt.get('boundaries') != plan['boundaries']
            or receipt.get('mode') != plan['mode'] or receipt.get('pipeline') != plan['pipeline']
            or receipt.get('sdk-initialization', False) != plan['sdk-initialization']):
        raise ValueError('wrong sealed selection or missing source-free receipt')
    expected = [(g['id'], row['path'], row['assertions']) for g in plan['groups'] for row in g['tests']]
    actual = receipt.get('files')
    if not isinstance(actual, list) or len(actual) != len(expected):
        raise ValueError('missing or unexpected sealed file coverage')
    for row, (group, path, count) in zip(actual, expected):
        if (row.get('group') != group or row.get('path') != path or row.get('pass') != count
                or type(row.get('pass')) is not int
                or any(type(row.get(k)) is not int or row[k] != 0 for k in ['fail', 'error'])
                or type(row.get('tests')) is not int or row['tests'] <= 0):
            raise ValueError('failed, empty or incorrect sealed test coverage: ' + path)
    if receipt.get('assertions') != plan['assertions']:
        raise ValueError('incorrect sealed assertion total')


def validate_initialization(plan, receipt):
    if plan['sdk-initialization']:
        if (not isinstance(receipt, dict) or receipt.get('status') != 'passed'
                or receipt.get('fresh-receiver') is not True or receipt.get('source-free') is not True
                or type(receipt.get('sdk-source-compiles')) is not int or receipt['sdk-source-compiles'] != 0):
            raise ValueError('missing fresh Source-free SDK application initialization control')
    elif receipt is not None:
        raise ValueError('unexpected SDK application initialization scope')


def validate_universal(receipt):
    if (receipt.get('status') != 'passed' or receipt.get('source_free_sdk') is not True
            or receipt.get('tampering_refused_before_initialization') is not True
            or receipt.get('missing_unit_refused_before_initialization') is not True
            or receipt.get('sealed_source_consumers', {}).get('status') != 'passed'):
        raise ValueError('missing universal sealed integrity controls')
    consumer = receipt.get('consumer', {})
    if (consumer.get('status') != 'passed' or consumer.get('legacy-compiles') != 0
            or any(consumer.get(key) is not True for key in ['actual-sealed-image', 'class-image-proof',
                                                           'packaged-macro-new-project', 'sdk-source-absent'])):
        raise ValueError('missing universal fresh source-free consumer proof')
