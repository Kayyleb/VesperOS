//! fuzzy.rs
//!
//! Typo tolerance: the trigrams of a query, and how many edits it is from the closest
//! part of a name.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

/// The distinct 3-character windows of `text`, at most `max` of them.
pub fn trigrams(text: &str, max: usize) -> Vec<String> {
    if max == 0 {
        return Vec::new();
    }
    let chars: Vec<char> = text.chars().collect();
    let mut out: Vec<String> = Vec::new();
    for w in chars.windows(3) {
        let g: String = w.iter().collect();
        if !out.contains(&g) {
            out.push(g);
            if out.len() == max {
                break;
            }
        }
    }
    out
}

/// The fewest insertions, deletions and substitutions that turn `pattern` into some
/// substring of `text` (Sellers' algorithm: free start and end in `text`).
pub fn substring_distance(pattern: &[char], text: &[char]) -> usize {
    let mut prev: Vec<usize> = vec![0; text.len() + 1];
    let mut cur: Vec<usize> = vec![0; text.len() + 1];
    for (i, &p) in pattern.iter().enumerate() {
        cur[0] = i + 1;
        for (j, &t) in text.iter().enumerate() {
            let substitute = prev[j] + usize::from(p != t);
            cur[j + 1] = substitute.min(prev[j + 1] + 1).min(cur[j] + 1);
        }
        std::mem::swap(&mut prev, &mut cur);
    }
    prev.into_iter().min().unwrap_or(pattern.len())
}

/// How many typos a query of `len` characters may have and still match. None up to 4
/// characters: one typo in so few matches far too many names ("taxi" in "syntax").
pub fn allowed_typos(len: usize) -> usize {
    match len {
        0..=4 => 0,
        5..=7 => 1,
        _ => 2,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn d(p: &str, t: &str) -> usize {
        substring_distance(&p.chars().collect::<Vec<_>>(), &t.chars().collect::<Vec<_>>())
    }

    #[test]
    fn distance_is_zero_for_a_substring() {
        assert_eq!(d("voice", "invoice-2026.pdf"), 0);
        assert_eq!(d("", "anything"), 0);
    }

    #[test]
    fn distance_counts_each_kind_of_edit() {
        assert_eq!(d("invoce", "invoice-2026.pdf"), 1); // missing letter
        assert_eq!(d("invoicce", "invoice-2026.pdf"), 1); // extra letter
        assert_eq!(d("inviice", "invoice-2026.pdf"), 1); // wrong letter
        assert_eq!(d("ivnoice", "invoice.pdf"), 2); // swapped letters are two edits
        assert_eq!(d("abc", ""), 3);
        assert_eq!(d("xyz", "invoice"), 3);
    }

    #[test]
    fn distance_works_on_characters_not_bytes() {
        assert_eq!(d("über", "Überweisung".to_lowercase().as_str()), 0);
        assert_eq!(d("uber", "überweisung"), 1);
        // é inside the pattern is one edit, not two bytes.
        assert_eq!(d("aéb", "xxaxbxx"), 1);
        assert_eq!(d("axb", "aéb"), 1);
    }

    #[test]
    fn trigrams_are_distinct_windows_and_capped() {
        assert_eq!(trigrams("invoce", 10), vec!["inv", "nvo", "voc", "oce"]);
        assert_eq!(trigrams("aaaa", 10), vec!["aaa"]);
        assert!(trigrams("ab", 10).is_empty());
        assert_eq!(trigrams("abcdef", 2), vec!["abc", "bcd"]);
        assert!(trigrams("abcdef", 0).is_empty());
        assert_eq!(trigrams("été!", 10), vec!["été", "té!"]);
    }

    #[test]
    fn allowed_typos_grow_with_length() {
        assert_eq!(allowed_typos(4), 0);
        assert_eq!(allowed_typos(5), 1);
        assert_eq!(allowed_typos(7), 1);
        assert_eq!(allowed_typos(8), 2);
    }
}
