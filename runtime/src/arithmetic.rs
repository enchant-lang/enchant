// Native rationale: these opcode tags are part of the kernel instruction representation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ArithOp {
    Add,
    Sub,
    Mul,
    Div,
    Quot,
    Rem,
    Lt,
    Le,
    Gt,
    Ge,
    Eq,
    Neq,
}

impl ArithOp {
    pub fn as_str(self) -> &'static str {
        match self {
            ArithOp::Add => "add",
            ArithOp::Sub => "sub",
            ArithOp::Mul => "mul",
            ArithOp::Div => "div",
            ArithOp::Quot => "quot",
            ArithOp::Rem => "rem",
            ArithOp::Lt => "lt",
            ArithOp::Le => "le",
            ArithOp::Gt => "gt",
            ArithOp::Ge => "ge",
            ArithOp::Eq => "eq",
            ArithOp::Neq => "neq",
        }
    }
}
