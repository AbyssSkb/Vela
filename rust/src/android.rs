use crate::api::node::host::service::Receiver;
use jni::{
    objects::{GlobalRef, JObject, JValue},
    JNIEnv, JavaVM,
};
use std::sync::{LazyLock, OnceLock};

static CONTEXT: OnceLock<(JavaVM, GlobalRef)> = OnceLock::new();

pub(crate) static RECEIVER: LazyLock<Receiver> = LazyLock::new(|| {
    Receiver::new(|| {
        with_application(|env, app| {
            env.call_method(app, "onIncomingRequest", "()V", &[])?;
            Ok(())
        });
    })
});

#[no_mangle]
pub extern "system" fn Java_com_example_vela_VelaApplication_updateReceiver(
    _env: JNIEnv,
    _app: JObject,
    sleeping: jni::sys::jboolean,
    network_changed: jni::sys::jboolean,
) {
    RECEIVER.update(sleeping != 0, network_changed != 0);
}

#[no_mangle]
pub extern "system" fn Java_com_example_vela_VelaApplication_stopReceiver(
    _env: JNIEnv,
    _app: JObject,
) {
    RECEIVER.stop();
}

#[no_mangle]
pub extern "system" fn Java_com_example_vela_VelaApplication_initializeIroh(
    mut env: JNIEnv,
    _application: JObject,
    context: JObject,
) {
    let result = (|| -> jni::errors::Result<()> {
        let vm = env.get_java_vm()?;
        let context = env.new_global_ref(context)?;
        CONTEXT.get_or_init(|| {
            // Both pointers must remain valid for the lifetime of the process.
            unsafe {
                iroh::dns::install_android_jni_context(
                    vm.get_java_vm_pointer().cast(),
                    context.as_obj().as_raw().cast(),
                );
            }
            (vm, context)
        });
        Ok(())
    })();
    if let Err(error) = result {
        let _ = env.throw_new("java/lang/IllegalStateException", error.to_string());
    }
}

fn with_application<T>(
    action: impl FnOnce(&mut JNIEnv, &JObject) -> jni::errors::Result<T>,
) -> Option<T> {
    let (vm, context) = CONTEXT.get()?;
    let mut env = vm.attach_current_thread().ok()?;
    match env.with_local_frame(16, |env| action(env, context.as_obj())) {
        Ok(value) => Some(value),
        Err(_) => {
            let _ = env.exception_clear();
            log::warn!("Android background operation unavailable");
            None
        }
    }
}

// Android normally filters mDNS while on Wi-Fi. This is not a CPU wake lock:
// ownership is scoped strictly to the discovery task, including task abort.
pub(crate) struct MulticastLock(GlobalRef);

pub(crate) fn multicast_lock() -> Option<MulticastLock> {
    with_application(|env, app| {
        let name = env.new_string("wifi")?;
        let wifi = env
            .call_method(
                app,
                "getSystemService",
                "(Ljava/lang/String;)Ljava/lang/Object;",
                &[JValue::Object(&name)],
            )?
            .l()?;
        let tag = env.new_string("Vela:discovery")?;
        let lock = env
            .call_method(
                &wifi,
                "createMulticastLock",
                "(Ljava/lang/String;)Landroid/net/wifi/WifiManager$MulticastLock;",
                &[JValue::Object(&tag)],
            )?
            .l()?;
        let reference = env.new_global_ref(&lock)?;
        env.call_method(&lock, "acquire", "()V", &[])?;
        Ok(MulticastLock(reference))
    })
}

impl Drop for MulticastLock {
    fn drop(&mut self) {
        with_application(|env, _| {
            env.call_method(self.0.as_obj(), "release", "()V", &[])?;
            Ok(())
        });
    }
}
