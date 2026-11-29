# Extended Python Code Generation

In this chapter, we’ll continue from where we left off in [Chapter 2](../ch2_minimal_python_codegen/minimal_python_codegen.md), expanding our template and Python code to support all zhsm features.

Here’s the state machine we finished with:

![Simple state machine](../ch2_minimal_python_codegen/pic/t2.png)

## Guards

Let's say we want to modify the state machine so that it only transitions from `B` to `C` if we press the `space` key twice in a short time, otherwise it stays in `B`.

To achieve this, we add a guard to the transition:

![t3](pic/t3.png)

Now, if you just press the `Code gen` button, the messages panel reports success, but take a look at `state_B` in `state_machine.py`:

``` python
    def state_B(self, event):
        if event == self.user_obj.EVENT_SPACE:

    def state_C(self, event):
```

The `SPACE` handler is empty, and Python refuses to even load the file:

```
IndentationError: expected an indented block after 'if' statement on line 19
```

The template engine doesn't complain about a missing dictionary key: it treats the value as undefined, and a loop over an undefined value simply generates nothing. So when a generated file looks wrong, the first thing to check is the data the template got. Let's take a look into the [IR](project/doc/tutorial.json) and find the descriptor for state `B`:

``` json
"state_1": {
    "signals": {
        "SPACE": {
            "name": "SPACE",
            "guards": {
                "double_space()": {
                    "guard_func": "double_space",
                    "guard_param": "",
                    "guard_neg": false,
                    "extend_super": false,
                    "target": "state_2",
                    "target_title": "C",
                    "lca": "__top__",
                    "funcs": [["c_entry", ""]],
                    "target_type": "normal"
                }
            }
        }
    },
    "guards": {},
    "title": "B",
    "num": 1
}
```

The issue lies in the `state_1.signals.SPACE.guards` dictionary, which contains only the key `double_space()`. However, the template assumes that a `""` key will always be present: `{% for func in signal.guards[""].funcs %}` loops over nothing.

(The template engine is not forgiving with syntax mistakes, though. A missing `{% endfor %}` or `{% endif %}`, an unclosed `{{`, a misspelled tag or an unknown filter fails the job, and the output file is left as it was. The messages panel names the template, the line and the problem, for example `rendering python_template.jinja failed: line 12: 'for' is not closed: expected 'else' or 'endfor'`. Errors that only show up while rendering, such as calling a function that doesn't exist, also fail the job, but their message is shorter and has no line number. Mistakes in the drawing's texts are reported in the messages panel with their location too, and clicking the message highlights the state or transition in the drawing.)

To resolve this, we can add an `if` statement around the signal code generator segment, like this:

``` jinja 
{% if '' in signal.guards %}
    {% for func in signal.guards[""].funcs %}
    self.user_obj.{{func[0]}}({{func[1]}})
    {% endfor %}
    {% if signal.guards[""].target %}
    self.state_func = self.state_{{signal.guards[""].target_title}}
    {% endif %}
{% endif %}
```

This ensures the code generator only attempts to process the `""` key if it exists in the `guards` dictionary. But the `SPACE` event handler of state `B` is still empty. Not good.

What we’ll need to do is iterate through all the guards in a signal and handle the `""` case separately. These are the components of the solution:

### Iterate through the guards

``` jinja
{% for guard_key, guard in signal.guards.items() | sort %}
...
{% endfor %}
```

Adding the `sort` filter at the end isn’t strictly necessary, but it ensures the generated code remains consistent even if you reorder the guards in the drawing. If you’re keeping the generated code in a version-controlled repository, this prevents irrelevant changes from cluttering your commits.

### Generate if statements for non-empty guards

``` jinja
{% if guard_key %}
  if self.user_obj.{{guard.guard_func}}({{guard.guard_param}}):
  ...
{% else %}
  ...
{% endif %}
```

### Generate function calls and state change

This is the same as before:

``` jinja
    {% for func in guard.funcs %}
self.user_obj.{{func[0]}}({{func[1]}})
    {% endfor %}
    {% if guard.target %}
self.state_func = self.state_{{guard.target_title}}
    {% endif %}
```

### Put it all together

``` jinja

{% for guard_key, guard in signal.guards.items() | sort %}
    {% if guard_key %}
if self.user_obj.{{guard.guard_func}}({{guard.guard_param}}):
        {% for func in guard.funcs %}
    self.user_obj.{{func[0]}}({{func[1]}})
        {% endfor %}
        {% if guard.target %}
    self.state_func = self.state_{{guard.target_title}}
        {% endif %}
    {% else %}
        {% for func in guard.funcs %}
self.user_obj.{{func[0]}}({{func[1]}})
        {% endfor %}
        {% if guard.target %}
self.state_func = self.state_{{guard.target_title}}
        {% endif %}
    {% endif %}
{% endfor %}
```

In the `else` branch of the `{% if guard_key %}` statement, we adjusted the code indentation to satisfy the Python interpreter, but that’s the only noteworthy change here.

The generated code looks all right:

``` python
def state_B(self, event):
    if event == self.user_obj.EVENT_SPACE:
        if self.user_obj.double_space():
            self.user_obj.c_entry()
            self.state_func = self.state_C
```

This only leaves implementing the `double_space` method in our `UserClass` ... class. Yeah, naming things is hard. Implementing this, not so much:

``` python
    def __init__(self):
        self.space_ts = time.time()

    def double_space(self):
        ts = time.time()
        if (ts - self.space_ts) < 0.5:
            return True
        
        self.space_ts = ts
        return False
```

In the constructor, we store a timestamp in the `space_ts` attribute. Each time the `double_space` method is called, we check if the current timestamp is within 0.5 seconds of the previous one. If it is, we return `True`; otherwise, we update `space_ts` and return `False`.

And now our code is working as expected.

## Guard with parameter

All is well, but that 0.5s threshold is hard coded into the guard method. We could just move it to the drawing to make it more obvious.

![t4](pic/t4.png)

Press the `Code gen` button and check the `state_machine.py` file. The `double_space` function call should now include `0.5` as a parameter. Since our template already handles function and guard parameters, no modifications were needed.  

Next, let's update our `main.py` to accommodate this change:

``` python
def double_space(self, threshold):
    ts = time.time()
    if (ts - self.space_ts) < threshold:
        return True
    
    self.space_ts = ts
    return False
```

That wasn’t too difficult.

## Completion guards

Let’s introduce a timeout reaction to our state machine. If the user doesn’t press `SPACE` within 3 seconds, a "Timeout" message will be displayed. The A-B-C loop will then pause and will only resume when the user presses `ENTER`.

The timeout functionality can be implemented using a completion guard that gets evaluated every time the `state_func` method is called in the state machine and no state change takes place. Instead of manually adding this guard to each state, we can create a parent state, `D`, and attach the guard to it. 

While we’re at it, let’s streamline the `UserClass` by leveraging the function parameter capability. We’ll replace all the `x_entry()` calls with `print("x")` calls, reducing the need for separate functions for each state. This leaves us with just one function to implement instead of one for every state.

![t5](pic/t5.png)

To make the `timeout` guard work, we need to reset the timer every time `SPACE` is pressed. This can be achieved by calling `reset_timer` within each `SPACE` event handler.
The only notable change here is adding the `SPACE` event handler to the body of `B`. This ensures the timer resets even if `SPACE` is pressed too late to trigger the transition to `C`.

Here is the updated `UserClass` after the refactor and the inclusion of the two new functions:

``` python
class UserClass:
    EVENT_SPACE = ' '
    EVENT_INIT  = 'i'
    EVENT_ENTER = '\r'

    def __init__(self):
        self.space_ts = time.time()
        self.timeout_ts = 0

    def double_space(self, threshold):
        ts = time.time()
        if (ts - self.space_ts) < threshold:
            return True
        
        self.space_ts = ts
        return False

    def print(self, s):
        print(s)

    def reset_timer(self):
        self.timeout_ts = time.time()

    def timeout(self, t):
        if (time.time() - self.timeout_ts) > t:
            return True
        
        return False
```

In the template, we iterate through the `guards` dictionary of each state and generate code for its values. Since we know there won't be any empty strings as guards, this simplifies the task. Here's the code:

``` jinja
{% for guard_key, guard in state.guards.items() | sort %}
if self.user_obj.{{guard.guard_func}}({{guard.guard_param}}):
    {% for func in guard.funcs %}
    self.user_obj.{{func[0]}}({{func[1]}})
    {% endfor %}
    {% if guard.target %}
    self.state_func = self.state_{{guard.target_title}}
    return
    {% endif %}
{% endfor %}
```

Completion guards must only run if the event didn't change the state, so every transition in the template now ends with a `return`: add one after each `self.state_func = ...` line in the event handlers too. The `return` after a completion guard's transition also makes sure that only one completion guard can change the state.

## Function call as state title

Our code works as intended, but it would be even better if it could return to the previously active state after a timeout, instead of always defaulting to `A`.

We can solve this by introducing support for function calls as state titles. To do this, we add a new child to `D` and set its title to `history()`. Then, in the `exit` handler of `D`, we save the current state function by calling a method from the user class and passing the state pointer as a parameter.

![t5](pic/t6.png)

We need to modify the template to generate a function call for transitions targeting the `history()` state. In our template, there are three instances of the following snippet:  

```jinja
{% if guard.target %}
...
{% endif %}
```

We'll replace each occurrence with this updated block (adjusting the indentation as necessary):  

```jinja
{% if guard.target_type == 'call' %}
  self.state_func = self.user_obj.{{guard.target_title}}(event{% if guard.target_params %}, {{guard.target_params}}{% endif %})
  return
{% else %}
  self.state_func = self.state_{{guard.target_title}}
  return
{% endif %}
```

Pretty straightforward. When the `target_type` is `"call"`, we generate a function call that gets the event and any parameters written in the state title (`target_params`). Otherwise, we fall back to a simple assignment as before.

Finally the update to UserClass:

``` python
class UserClass:
    ...

    def __init__(self):
        ...
        self.saved_state = None
        
    def save_history(self, state):
        self.saved_state = state

    def history(self, event):
        return self.saved_state

    ...
```
We simply take the state passed to the `save_history` method, store it in an attribute, and return it when `history` is called.

## Generating a user base class

There is only one thing left to add to our template: generating a base class for the user interface. Up until this point, we’ve been eyeballing the drawing or the generated state machine code to figure out the structure of the `UserClass`. Wouldn't it be convenient to have a base class that already includes all the signals and methods?

To make this feature genuinely useful, let’s add a few notes to the drawing:

![Adding notes to a drawing](pic/t7.png)

You can add notes to a signal or function by clicking on its name (not the line) and then typing in the `Text` field. There's no need to press the `Apply` button; the notes will be saved automatically. (Unfortunately adding notes to state titles is not possible at the moment.)

We aim to generate something like this:

``` python
class MyStateMachineInterface:
    EVENT_INIT  = None # Init event
    EVENT_ENTER = None # This event is generated when the user presses the enter button.
    EVENT_SPACE = None # This event is generated when the user presses the spacebar.

    def reset_timer(self):
        """Save the actual time in an internal variable."""
        pass

    def print(self, *args, **kwargs):
        """Just print the string parameter in the console."""
        pass

    def save_history(self, *args, **kwargs):
        """Save the actual state into an internal variable."""
        pass

    def double_space(self, *args, **kwargs):
        """Return true, if the spacebar was pressed twice within the time window given as parameter."""
        return False

    def timeout(self, *args, **kwargs):
        """Return true, if the elapsed time since the last reset_timer call is greater than the time given in the argument."""
        return False

    def history(self, event):
        """Return a state method."""
        return None
```

Let's get to it. First just generate the class and the signals with the notes:

``` jinja
class {{data.template_params.class_name}}Interface:
    EVENT_INIT  = None # Init event
    {% for signal in data.user_signals %}
    EVENT_{{signal}} = None {% if signal in data.notes %}# {{data.notes[signal]}}
                            {% endif %}
    {% endfor %}
```

Next go through `user_funcs`, `user_guards` and just generate the methods:

``` jinja
    {% for func in data.user_funcs %}
    def {{func}}(self):
        {% if func in data.notes %}
        """{{data.notes[func]}}"""
        {% endif %}
        pass

    {% endfor %}
    
    {% for func in data.user_guards %}
    def {{func}}(self):
        {% if func in data.notes %}
        """{{data.notes[func]}}"""
        {% endif %}
        return False

    {% endfor %}
```

Here, the two for-loops are nearly identical; the only difference is that for guards, a `return` statement is included instead of a simple `pass`.

Generating code for the `user_inc_funcs` and `user_inc_guards` are almost the same. However, since these methods accept arguments of unspecified types, we just drop in the parameter black hole: `*args, **kwargs`. Those will eat up any arguments thrown at them.


``` jinja
    {% for func in data.user_inc_funcs %}
    def {{func}}(self, *args, **kwargs):
        {% if func in data.notes %}
        """{{data.notes[func]}}"""
        {% endif %}
        pass

    {% endfor %}

    {% for func in data.user_inc_guards %}
    def {{func}}(self, *args, **kwargs):
        {% if func in data.notes %}
        """{{data.notes[func]}}"""
        {% endif %}
        return False

    {% endfor %}
```

And the final touch is generating methods for function call states. The state machine calls them with the event, so they take it as a parameter:

``` jinja
    {% for state in data.states.values() if state.type == 'call' %}
    def {{state.title}}(self, event):
        """Return a state method."""
        return None
    {% endfor %}
```

If we make our `UserClass` inherit `state_machine.MyStateMachineInterface` our IDE can help us displaying docstrings for the methods:

``` python
class UserClass(state_machine.MyStateMachineInterface):
    ...
```

With that, our Python code generator is now complete. The finished template is in [project/.chsm/python_template.jinja](project/.chsm/python_template.jinja). It also handles negated guards: `{% if guard.guard_neg %}not {% endif %}` in front of the guard call turns `[not timeout(3)]` into `if not self.user_obj.timeout(3):`.

---

[Next chapter](../ch5_refactor_switch_case_machine/c_switch_case_refactor.md)