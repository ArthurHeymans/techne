{
    let rem = len % PAGE;
    if rem == 0 { len } else { len + (PAGE - rem) }
}
