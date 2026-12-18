//! Embedded uncompressed 32-bit ICO frames, shared by the two tray hosts and winit.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Icon {
    #[default]
    Idle,
    Recording,
    Recovering,
    Processing,
}

impl Icon {
    pub fn frames(self) -> impl Iterator<Item = (usize, &'static [u8])> {
        let data: &[u8] = match self {
            Self::Idle => include_bytes!("../../icons/mic.ico"),
            Self::Recording => include_bytes!("../../icons/record.ico"),
            Self::Recovering => include_bytes!("../../icons/recover.ico"),
            Self::Processing => include_bytes!("../../icons/message.ico"),
        };
        data[6..]
            .as_chunks::<16>()
            .0
            .iter()
            .take(data[4] as usize)
            .map(move |entry| {
                let number = |offset| {
                    u32::from_le_bytes(entry[offset..offset + 4].try_into().unwrap()) as usize
                };
                let start = number(12);
                (usize::from(entry[0]), &data[start..start + number(8)])
            })
    }
    pub fn rgba(n: usize, dib: &[u8]) -> Vec<u8> {
        dib[40..40 + 4 * n * n]
            .chunks_exact(4 * n)
            .rev()
            .flat_map(|row| {
                row.as_chunks::<4>()
                    .0
                    .iter()
                    .flat_map(|p| [p[2], p[1], p[0], p[3]])
            })
            .collect()
    }
}

#[test]
fn distinct_multisize_icons() {
    let mut seen = std::collections::HashSet::new();
    for icon in [
        Icon::Idle,
        Icon::Recording,
        Icon::Recovering,
        Icon::Processing,
    ] {
        assert_eq!(
            icon.frames().map(|(n, _)| n).collect::<Vec<_>>(),
            [16, 20, 24, 32, 40, 48, 64]
        );
        for (n, dib) in icon.frames() {
            assert_eq!(dib[14], 32);
            let pixels = Icon::rgba(n, dib);
            assert_eq!(pixels.len(), n * n * 4);
            assert!(seen.insert(pixels));
        }
    }
}
