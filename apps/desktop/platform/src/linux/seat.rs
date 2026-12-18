//! wl-clipboard-rs handles the data pipes. Keep one independent protocol
//! connection open across the transaction to observe offer replacement,
//! including a new selection with exactly the same MIME list and contents.
use anyhow::{Context, Result, ensure};
use wayland_client::{
    Connection, Dispatch, EventQueue, QueueHandle, delegate_noop, event_created_child,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_registry, wl_seat},
};
use wayland_protocols::ext::data_control::v1::client::{
    ext_data_control_device_v1 as ext, ext_data_control_manager_v1::ExtDataControlManagerV1 as Ext,
    ext_data_control_offer_v1::ExtDataControlOfferV1 as ExtOffer,
};
use wayland_protocols_wlr::data_control::v1::client::{
    zwlr_data_control_device_v1 as wlr,
    zwlr_data_control_manager_v1::ZwlrDataControlManagerV1 as Wlr,
    zwlr_data_control_offer_v1::ZwlrDataControlOfferV1 as WlrOffer,
};

#[derive(Default)]
struct State {
    name: Option<String>,
    revision: u64,
    invalid: bool,
    id: u32,
}
impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        s: &mut Self,
        _: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            wl_registry::Event::GlobalRemove { name } if name == s.id => s.invalid = true,
            wl_registry::Event::Global { interface, .. } if interface == "wl_seat" => {
                s.invalid = true
            }
            _ => (),
        }
    }
}
impl Dispatch<wl_seat::WlSeat, ()> for State {
    fn event(
        s: &mut Self,
        _: &wl_seat::WlSeat,
        event: wl_seat::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let wl_seat::Event::Name { name } = event {
            s.invalid |= s.name.is_some();
            s.name = Some(name);
        }
    }
}
macro_rules! monitor {
    ($manager:ident,$protocol:ident,$device:ident,$offer:ident)=>{
        delegate_noop!(State:ignore $manager);
        delegate_noop!(State:ignore $offer);
        impl Dispatch<$protocol::$device,()> for State{
            event_created_child!(State,$protocol::$device,[$protocol::EVT_DATA_OFFER_OPCODE=>($offer,())]);
            fn event(s:&mut Self,_:&$protocol::$device,event:$protocol::Event,_:&(),_:&Connection,_:&QueueHandle<Self>){
                match event{
                    $protocol::Event::Selection{..}=>s.revision+=1,
                    $protocol::Event::Finished=>s.invalid=true,
                    _=>()
                }
            }
        }
    }
}
monitor!(Wlr, wlr, ZwlrDataControlDeviceV1, WlrOffer);
monitor!(Ext, ext, ExtDataControlDeviceV1, ExtOffer);

pub(super) struct Seat {
    queue: EventQueue<State>,
    state: State,
    baseline: u64,
    pub name: String,
}
fn single(ids: &[u32]) -> Result<u32> {
    let [id] = ids else {
        anyhow::bail!("无法确定唯一输入席位")
    };
    Ok(*id)
}
impl Seat {
    pub fn open() -> Result<Option<Self>> {
        let conn = Connection::connect_to_env()?;
        let (globals, mut queue) = registry_queue_init::<State>(&conn)?;
        let handle = queue.handle();
        let ids = globals.contents().with_list(|list| {
            list.iter()
                .filter(|g| g.interface == "wl_seat")
                .map(|g| g.name)
                .collect::<Vec<_>>()
        });
        let id = single(&ids)?;
        let seat = globals.bind::<wl_seat::WlSeat, _, _>(&handle, 2..=2, ())?;
        if let Ok(manager) = globals.bind::<Ext, _, _>(&handle, 1..=1, ()) {
            manager.get_data_device(&seat, &handle, ());
        } else if let Ok(manager) = globals.bind::<Wlr, _, _>(&handle, 1..=2, ()) {
            manager.get_data_device(&seat, &handle, ());
        } else {
            return Ok(None);
        }
        let mut state = State {
            id,
            ..Default::default()
        };
        queue.roundtrip(&mut state)?;
        let name = state.name.clone().context("席位未命名")?;
        ensure!(
            !state.invalid && !name.is_empty() && state.revision == 1,
            "无法监视剪贴板"
        );
        Ok(Some(Self {
            baseline: state.revision,
            queue,
            state,
            name,
        }))
    }
    pub fn current(&mut self, writes: u64) -> bool {
        self.queue.roundtrip(&mut self.state).is_ok()
            && !self.state.invalid
            && self.state.revision == self.baseline + writes
    }
}
#[test]
fn reject_missing_or_ambiguous_seats() {
    assert!(single(&[]).is_err());
    assert!(single(&[3, 5]).is_err());
    assert_eq!(single(&[5]).unwrap(), 5);
}
