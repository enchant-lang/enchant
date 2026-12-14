// Native rationale: the bytecode kernel must boot without an Enchant evaluator or compiler.
//! Dependency-free bytecode execution for trusted modules.
//! The CLI links these same sources with compiler and host adapters.
#[path = "../src/arithmetic.rs"]
pub mod arithmetic;
#[path = "../src/numeric.rs"]
pub mod numeric;
#[path = "../src/value.rs"]
pub mod value;
#[path = "../src/vm.rs"]
pub mod vm;

mod closure_edges {
    use crate::value::ownership::Trial;
    use std::sync::Arc;
    // The standalone VM has no Enchant evaluator frames. Foreign closures
    // stay opaque, so any cells they hold remain external GC roots.
    pub(crate) fn trace(
        _: &mut Trial<'_>,
        _: usize,
        _: &Arc<dyn std::any::Any + Send + Sync>,
        _: usize,
    ) {
    }
}

#[test]
fn execute_without_compiler_or_host() {
    use arithmetic::ArithOp;
    use value::Value;
    use vm::*;
    let module = BytecodeModule {
        ns: "example".into(),
        funcs: vec![BytecodeFn {
            name: "add".into(),
            arity: 2,
            num_regs: 3,
            code: vec![Op::Arith(ArithOp::Add, 2, 0, 1), Op::Return(2)],
            consts: vec![],
        }],
        by_name: Default::default(),
        init_fn: None,
    };
    let result = Vm::new(true).call(&module, 0, &[Value::int(17), Value::int(25)]);
    assert_eq!(result, Value::int(42));
}
