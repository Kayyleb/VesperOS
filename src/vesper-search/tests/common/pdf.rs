//! pdf.rs
//!
//! PDFs written by hand, for the tests of their reader.
//!
//! Author: Kayyleb
//! Created: 2026-12-28
//! License: GPL-3.0-or-later

/// A PDF of these objects, numbered from 1, the first of them its catalog. `more` goes into
/// the trailer.
pub fn file_of(objects: &[Vec<u8>], more: &str) -> Vec<u8> {
    let mut out = b"%PDF-1.4\n".to_vec();
    let mut places = Vec::new();
    for (i, object) in objects.iter().enumerate() {
        places.push(out.len());
        out.extend(format!("{} 0 obj\n", i + 1).bytes());
        out.extend(object);
        out.extend(b"\nendobj\n");
    }
    let table = out.len();
    out.extend(format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).bytes());
    for at in places {
        out.extend(format!("{at:010} 00000 n \n").bytes());
    }
    let size = objects.len() + 1;
    out.extend(
        format!("trailer\n<< /Size {size} /Root 1 0 R {more} >>\nstartxref\n{table}\n%%EOF\n").bytes(),
    );
    out
}

pub fn stream(entries: &str, data: &[u8]) -> Vec<u8> {
    let mut out = format!("<< {entries} /Length {} >>\nstream\n", data.len()).into_bytes();
    out.extend(data);
    out.extend(b"\nendstream");
    out
}

/// One page for each of these, a line of text for each of its lines.
pub fn pages(texts: &[&str], more: &str) -> Vec<u8> {
    let kids: Vec<String> = (0..texts.len()).map(|i| format!("{} 0 R", 4 + 2 * i)).collect();
    let kids = kids.join(" ");
    let mut objects = vec![
        b"<< /Type /Catalog /Pages 2 0 R >>".to_vec(),
        format!("<< /Type /Pages /Kids [{kids}] /Count {} >>", texts.len()).into_bytes(),
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".to_vec(),
    ];
    for (i, text) in texts.iter().enumerate() {
        let content = 5 + 2 * i;
        objects.push(
            format!(
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents {content} 0 R \
                 /Resources << /Font << /F 3 0 R >> >> >>"
            )
            .into_bytes(),
        );
        let lines: Vec<String> = text.lines().map(|l| format!("({l}) Tj T* ")).collect();
        let lines = lines.concat();
        objects.push(stream(
            "",
            format!("BT /F 12 Tf 14 TL 50 700 Td {lines}ET").as_bytes(),
        ));
    }
    file_of(&objects, more)
}
