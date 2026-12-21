#[derive(Default)]
pub struct Lifecycle {
    generation: i64,
    running: bool,
    disposed: bool,
}
impl Lifecycle {
    fn current(&self, generation: i64) -> bool {
        self.running && !self.disposed && self.generation == generation
    }
    fn advance(&mut self) -> i64 {
        self.generation = self.generation.wrapping_add(1);
        self.generation
    }
}
#[no_mangle]
pub extern "C" fn rq_fssn_ingress_create_v1() -> *mut Lifecycle {
    Box::into_raw(Box::new(Lifecycle::default()))
}
#[no_mangle]
pub unsafe extern "C" fn rq_fssn_ingress_destroy_v1(state: *mut Lifecycle) {
    if !state.is_null() {
        drop(unsafe { Box::from_raw(state) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_fssn_ingress_step_v1(state: *mut Lifecycle, op: i32, arg: i64) -> i64 {
    let Some(state) = (unsafe { state.as_mut() }) else {
        return -1;
    };
    match op {
        0 => {
            if state.running || state.disposed || arg == 0 {
                -1
            } else {
                state.running = true;
                state.advance()
            }
        }
        1 => state.current(arg) as i64,
        2 => {
            if state.current(arg) {
                state.advance()
            } else {
                -1
            }
        }
        3 => {
            state.running = false;
            state.advance();
            (!state.disposed) as i64
        }
        4 => state.disposed as i64,
        5 => {
            state.disposed = true;
            0
        }
        6 => (arg == 200) as i64,
        7 => (arg != 0) as i64,
        _ => -1,
    }
}
