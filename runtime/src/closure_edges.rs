// Native rationale: closure tracing requires direct access to host-owned capture frames.
//! Only the host evaluator knows the layout of captured Enchant closures.
use crate::macro_eval::{EnvFrame, UserFn};
use crate::value::ownership::Trial;
use std::sync::Arc;
impl Trial<'_> {
    fn frame(&mut self, p: usize, frame: &Arc<EnvFrame>, d: usize) {
        if d == 0 || self.fuel == 0 {
            return;
        }
        let Some(n) = self.arc(p, frame) else { return };
        for (_, v) in &frame.slots {
            self.value(n, v, d - 1);
        }
        if let Some(up) = &frame.parent {
            self.frame(n, up, d - 1);
        }
    }
}
pub(crate) fn trace(
    trial: &mut Trial<'_>,
    n: usize,
    a: &Arc<dyn std::any::Any + Send + Sync>,
    d: usize,
) {
    if let Some(f) = a.downcast_ref::<UserFn>() {
        if let Some(id) = trial.arc(n, a) {
            if let Some(env) = &f.env {
                trial.frame(id, env, d);
            }
            for clause in &f.clauses {
                for x in clause
                    .params
                    .iter()
                    .chain(&clause.body)
                    .chain(&clause.guard)
                    .chain(&clause.variadic)
                {
                    trial.value(id, x, d);
                }
            }
        }
    }
}
